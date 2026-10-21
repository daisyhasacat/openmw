#include "frameallocator.hpp"

#include <algorithm>

namespace Metal
{
    namespace
    {
        constexpr std::size_t sInitialSize = 4 * 1024 * 1024;
        // Covers every alignment Metal requires for buffer offsets.
        constexpr std::size_t sAlignment = 256;

        std::size_t alignUp(std::size_t value)
        {
            return (value + sAlignment - 1) & ~(sAlignment - 1);
        }
    }

    FrameAllocator::FrameAllocator(id<MTLDevice> device)
        : mDevice(device)
    {
    }

    void FrameAllocator::beginFrame(std::size_t frameIndex)
    {
        mFrameIndex = frameIndex;
        __strong id<MTLBuffer>& buffer = mBuffers[mFrameIndex];

        const std::size_t wanted = std::max(sInitialSize, mRequested);
        if (buffer == nil || buffer.length < wanted)
        {
            const std::size_t size = std::max(wanted, buffer == nil ? 0 : static_cast<std::size_t>(buffer.length) * 2);
            buffer = [mDevice newBufferWithLength:size options:MTLResourceStorageModeShared];
            buffer.label = @"Frame upload buffer";
        }

        mOffset = 0;
        mRequested = 0;
    }

    FrameAllocator::Allocation FrameAllocator::allocate(std::size_t size)
    {
        const std::size_t aligned = alignUp(size);
        mRequested += aligned;

        id<MTLBuffer> buffer = mBuffers[mFrameIndex];
        if (mOffset + aligned <= buffer.length)
        {
            Allocation allocation{ buffer, mOffset, static_cast<char*>(buffer.contents) + mOffset };
            mOffset += aligned;
            return allocation;
        }

        // Out of room this frame: hand out a one-off buffer, and grow the frame buffer on its next use.
        id<MTLBuffer> overflow = [mDevice newBufferWithLength:aligned options:MTLResourceStorageModeShared];
        return Allocation{ overflow, 0, overflow.contents };
    }
}
