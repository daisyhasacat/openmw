#include "geometrycache.hpp"

#include <cstring>

#include <osg/PrimitiveSet>

#include "frameallocator.hpp"
#include "incrementalsweep.hpp"

namespace Metal
{
    namespace
    {
        // Buffers unused for this many frames are released.
        constexpr unsigned sUnusedFrameLimit = 300;
        // Scanning every buffer costs time in proportion to the loaded geometry, so each frame scans a slice and a full
        // pass takes this many frames.
        constexpr std::size_t sSweepFrames = 64;

        // Rewrites a primitive Metal cannot draw as a triangle list, or a line list for line loops.
        void appendConverted(GLenum mode, const std::vector<unsigned>& vertices, std::vector<std::uint32_t>& out)
        {
            const std::size_t count = vertices.size();
            switch (mode)
            {
                case GL_TRIANGLE_FAN:
                case GL_POLYGON:
                    for (std::size_t i = 1; i + 1 < count; ++i)
                        out.insert(out.end(), { vertices[0], vertices[i], vertices[i + 1] });
                    break;
                case GL_QUADS:
                    for (std::size_t i = 0; i + 3 < count; i += 4)
                        out.insert(out.end(),
                            { vertices[i], vertices[i + 1], vertices[i + 2], vertices[i], vertices[i + 2],
                                vertices[i + 3] });
                    break;
                case GL_QUAD_STRIP:
                    for (std::size_t i = 0; i + 3 < count; i += 2)
                        out.insert(out.end(),
                            { vertices[i], vertices[i + 1], vertices[i + 3], vertices[i], vertices[i + 3],
                                vertices[i + 2] });
                    break;
                case GL_LINE_LOOP:
                    for (std::size_t i = 0; count > 1 && i < count; ++i)
                        out.insert(out.end(), { vertices[i], vertices[(i + 1) % count] });
                    break;
                default:
                    break;
            }
        }
    }

    GeometryCache::GeometryCache(id<MTLDevice> device)
        : mPool(device)
    {
    }

    void GeometryCache::beginFrame(unsigned frameNumber)
    {
        mFrameNumber = frameNumber;
        mPool.beginFrame(frameNumber);
    }

    void GeometryCache::releasePooled(Entry& entry)
    {
        mPool.release(entry.mPooled);
        entry.mPooled = BufferPool::Range{};
    }

    GeometryCache::Entry& GeometryCache::lookup(
        std::unordered_map<const void*, Entry>& map, const osg::BufferData& data, bool& upToDate)
    {
        Entry& entry = map[&data];
        entry.mLastUseFrame = mFrameNumber;

        if (entry.mSource.get() != &data)
        {
            // A new object at the address of a deleted one
            releasePooled(entry);
            entry = Entry{};
            entry.mSource = &data;
            entry.mModifiedCount = data.getModifiedCount();
            entry.mLastChangeFrame = mFrameNumber;
            entry.mLastUseFrame = mFrameNumber;
            upToDate = false;
            return entry;
        }

        if (entry.mModifiedCount != data.getModifiedCount())
        {
            // Changing again soon after the last change: stream it every frame from now on.
            if (mFrameNumber - entry.mLastChangeFrame <= 2)
                entry.mDynamic = true;
            entry.mModifiedCount = data.getModifiedCount();
            entry.mLastChangeFrame = mFrameNumber;
            upToDate = false;
            return entry;
        }

        // Streamed data lives in the frame allocator, so it has to be copied again every frame.
        upToDate = entry.mRange.mBuffer != nil && (!entry.mDynamic || entry.mUploadFrame == mFrameNumber);
        return entry;
    }

    BufferRange GeometryCache::upload(Entry& entry, const void* bytes, std::size_t size, FrameAllocator* allocator)
    {
        entry.mUploadFrame = mFrameNumber;
        releasePooled(entry);
        if (size == 0)
        {
            entry.mRange = BufferRange{};
            return entry.mRange;
        }

        if (entry.mDynamic && allocator != nullptr)
        {
            const FrameAllocator::Allocation allocation = allocator->allocate(size);
            std::memcpy(allocation.mData, bytes, size);
            entry.mRange = BufferRange{ allocation.mBuffer, allocation.mOffset };
        }
        else
        {
            entry.mPooled = mPool.allocate(size);
            std::memcpy(entry.mPooled.mData, bytes, size);
            entry.mRange = BufferRange{ entry.mPooled.mBuffer, entry.mPooled.mOffset };
        }
        return entry.mRange;
    }

    BufferRange GeometryCache::getBuffer(const osg::BufferData& data, FrameAllocator& allocator)
    {
        bool upToDate = false;
        Entry& entry = lookup(mBuffers, data, upToDate);
        if (upToDate)
            return entry.mRange;
        return upload(entry, data.getDataPointer(), data.getTotalDataSize(), &allocator);
    }

    BufferRange GeometryCache::getIndexBuffer(const osg::BufferData& data, FrameAllocator& allocator)
    {
        bool upToDate = false;
        Entry& entry = lookup(mIndexBuffers, data, upToDate);
        if (upToDate)
            return entry.mRange;

        if (const auto* bytes = dynamic_cast<const osg::DrawElementsUByte*>(&data))
        {
            mScratch.resize(bytes->size() * sizeof(std::uint16_t));
            auto* widened = reinterpret_cast<std::uint16_t*>(mScratch.data());
            for (std::size_t i = 0; i < bytes->size(); ++i)
                widened[i] = (*bytes)[i];
            return upload(entry, mScratch.data(), mScratch.size(), &allocator);
        }

        return upload(entry, data.getDataPointer(), data.getTotalDataSize(), &allocator);
    }

    ConvertedIndices GeometryCache::getConvertedIndices(const osg::PrimitiveSet& primitiveSet)
    {
        bool upToDate = false;
        Entry& entry = lookup(mConvertedIndices, primitiveSet, upToDate);
        if (upToDate)
            return ConvertedIndices{ entry.mRange, entry.mCount };

        std::vector<std::uint32_t> converted;
        std::vector<unsigned> vertices;
        const GLenum mode = primitiveSet.getMode();

        if (const auto* lengths = dynamic_cast<const osg::DrawArrayLengths*>(&primitiveSet))
        {
            unsigned first = static_cast<unsigned>(lengths->getFirst());
            for (const GLsizei length : *lengths)
            {
                vertices.clear();
                for (GLsizei i = 0; i < length; ++i)
                    vertices.push_back(first + static_cast<unsigned>(i));
                appendConverted(mode, vertices, converted);
                first += static_cast<unsigned>(length);
            }
        }
        else
        {
            for (unsigned i = 0; i < primitiveSet.getNumIndices(); ++i)
                vertices.push_back(primitiveSet.index(i));
            appendConverted(mode, vertices, converted);
        }

        entry.mCount = converted.size();
        // Index data for a primitive set rarely changes, so it is never streamed.
        entry.mDynamic = false;
        upload(entry, converted.data(), converted.size() * sizeof(std::uint32_t), nullptr);
        return ConvertedIndices{ entry.mRange, entry.mCount };
    }

    void GeometryCache::collectGarbage()
    {
        const auto expired = [this](const auto& item) {
            return item.second.mSource.get() == nullptr || mFrameNumber - item.second.mLastUseFrame > sUnusedFrameLimit;
        };
        const auto erased = [this](Entry& entry) { releasePooled(entry); };
        sweepBuckets(mBuffers, mSweepCursors[0], sSweepFrames, expired, mSweepScratch, erased);
        sweepBuckets(mIndexBuffers, mSweepCursors[1], sSweepFrames, expired, mSweepScratch, erased);
        sweepBuckets(mConvertedIndices, mSweepCursors[2], sSweepFrames, expired, mSweepScratch, erased);
    }
}
