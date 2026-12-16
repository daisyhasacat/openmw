#ifndef OPENMW_COMPONENTS_METAL_BUFFERPOOL_H
#define OPENMW_COMPONENTS_METAL_BUFFERPOOL_H

#import <Metal/Metal.h>

#include <cstddef>
#include <cstdint>
#include <deque>
#include <vector>

namespace Metal
{
    /// Hands out ranges of a few large shared buffers instead of one buffer each. Consecutive draws then mostly bind
    /// the same buffer at another offset, which the driver handles far more cheaply than a new buffer: each distinct
    /// buffer bound to an encoder costs resource tracking and retaining.
    ///
    /// Ranges are grouped in size classes a quarter of a power of two apart, so a freed range is reused by any later
    /// allocation of its class. Large allocations get a buffer of their own. A freed range is only reused once the
    /// frames that could still read it have finished.
    class BufferPool
    {
    public:
        struct Range
        {
            id<MTLBuffer> mBuffer = nil;
            NSUInteger mOffset = 0;
            void* mData = nullptr;
            // The size class, or -1 for a buffer of its own
            int mClass = -1;
            std::uint32_t mSlab = 0;
        };

        explicit BufferPool(id<MTLDevice> device);

        void beginFrame(unsigned frameNumber);

        Range allocate(std::size_t size);
        void release(const Range& range);

    private:
        struct Block
        {
            std::uint32_t mSlab;
            NSUInteger mOffset;
        };

        struct PendingBlock
        {
            Block mBlock;
            int mClass;
            unsigned mFrame;
        };

        id<MTLDevice> mDevice;
        unsigned mFrameNumber = 0;
        std::vector<std::size_t> mClassSizes;
        std::vector<std::vector<Block>> mFree;
        std::deque<PendingBlock> mPending;
        std::vector<id<MTLBuffer>> mSlabs;
        NSUInteger mSlabOffset = 0;
    };
}

#endif
