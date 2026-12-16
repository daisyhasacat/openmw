#ifndef OPENMW_COMPONENTS_METAL_GEOMETRYCACHE_H
#define OPENMW_COMPONENTS_METAL_GEOMETRYCACHE_H

#import <Metal/Metal.h>

#include <cstdint>
#include <unordered_map>
#include <vector>

#include <osg/observer_ptr>

#include "bufferpool.hpp"

namespace osg
{
    class BufferData;
    class PrimitiveSet;
}

namespace Metal
{
    class FrameAllocator;

    /// A range of a Metal buffer holding vertex or index data.
    struct BufferRange
    {
        id<MTLBuffer> mBuffer = nil;
        NSUInteger mOffset = 0;
    };

    /// Converted index data for a primitive set Metal cannot draw directly.
    struct ConvertedIndices
    {
        BufferRange mRange;
        NSUInteger mCount = 0;
    };

    /// Uploads OSG vertex arrays and index lists to Metal buffers. Data that does not change is uploaded once.
    /// Data that changes every frame, such as skinned vertices, is copied into the frame allocator instead.
    class GeometryCache
    {
    public:
        explicit GeometryCache(id<MTLDevice> device);

        void beginFrame(unsigned frameNumber);

        BufferRange getBuffer(const osg::BufferData& data, FrameAllocator& allocator);

        /// 8-bit indices are widened to 16 bits, since Metal has no 8-bit index type.
        BufferRange getIndexBuffer(const osg::BufferData& data, FrameAllocator& allocator);

        /// Triangle fans, quads, quad strips and polygons as a 32-bit triangle list, and line loops as a 32-bit line
        /// list.
        ConvertedIndices getConvertedIndices(const osg::PrimitiveSet& primitiveSet);

        /// Drops buffers whose source is gone or that have not been used for a while.
        void collectGarbage();

    private:
        struct Entry
        {
            osg::observer_ptr<const osg::BufferData> mSource;
            unsigned mModifiedCount = 0;
            unsigned mLastChangeFrame = 0;
            unsigned mLastUseFrame = 0;
            unsigned mUploadFrame = 0;
            bool mDynamic = false;
            BufferRange mRange;
            NSUInteger mCount = 0;
            // The pool range mRange is in, if any; streamed data is in the frame allocator instead.
            BufferPool::Range mPooled;
        };

        Entry& lookup(std::unordered_map<const void*, Entry>& map, const osg::BufferData& data, bool& upToDate);
        BufferRange upload(Entry& entry, const void* bytes, std::size_t size, FrameAllocator* allocator);
        void releasePooled(Entry& entry);

        BufferPool mPool;
        unsigned mFrameNumber = 0;
        std::size_t mSweepCursors[3]{};
        std::vector<const void*> mSweepScratch;
        std::unordered_map<const void*, Entry> mBuffers;
        std::unordered_map<const void*, Entry> mIndexBuffers;
        std::unordered_map<const void*, Entry> mConvertedIndices;
        std::vector<std::uint8_t> mScratch;
    };
}

#endif
