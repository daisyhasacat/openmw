#include "bufferpool.hpp"

#include <algorithm>

#include "frameallocator.hpp"

namespace Metal
{
    namespace
    {
        constexpr std::size_t sMinClassSize = 256;
        // Larger allocations get a buffer of their own.
        constexpr std::size_t sMaxClassSize = 1 << 20;
        constexpr NSUInteger sSlabSize = 32 << 20;
        // A range freed in frame N may still be read by the GPU until frame N + sMaxFramesInFlight has finished.
        constexpr unsigned sReuseDelay = sMaxFramesInFlight + 1;
    }

    BufferPool::BufferPool(id<MTLDevice> device)
        : mDevice(device)
    {
        // Sizes a quarter of a power of two apart waste at most a fifth of a range.
        for (std::size_t size = sMinClassSize; size <= sMaxClassSize;)
        {
            mClassSizes.push_back(size);
            const std::size_t step = std::max(sMinClassSize, std::size_t{ 1 } << (63 - __builtin_clzll(size) - 2));
            size += step;
        }
        mFree.resize(mClassSizes.size());
    }

    void BufferPool::beginFrame(unsigned frameNumber)
    {
        mFrameNumber = frameNumber;
        while (!mPending.empty() && mFrameNumber - mPending.front().mFrame > sReuseDelay)
        {
            mFree[mPending.front().mClass].push_back(mPending.front().mBlock);
            mPending.pop_front();
        }
    }

    BufferPool::Range BufferPool::allocate(std::size_t size)
    {
        const auto found = std::lower_bound(mClassSizes.begin(), mClassSizes.end(), size);
        if (size == 0 || found == mClassSizes.end())
        {
            id<MTLBuffer> buffer = [mDevice newBufferWithLength:std::max<std::size_t>(size, 1)
                                                        options:MTLResourceStorageModeShared];
            return Range{ buffer, 0, buffer.contents, -1 };
        }

        const int cls = static_cast<int>(found - mClassSizes.begin());
        Block block;
        if (!mFree[cls].empty())
        {
            block = mFree[cls].back();
            mFree[cls].pop_back();
        }
        else
        {
            const NSUInteger classSize = mClassSizes[cls];
            if (mSlabs.empty() || mSlabOffset + classSize > sSlabSize)
            {
                mSlabs.push_back([mDevice newBufferWithLength:sSlabSize options:MTLResourceStorageModeShared]);
                mSlabOffset = 0;
            }
            block = Block{ static_cast<std::uint32_t>(mSlabs.size() - 1), mSlabOffset };
            mSlabOffset += classSize;
        }

        id<MTLBuffer> slab = mSlabs[block.mSlab];
        return Range{ slab, block.mOffset, static_cast<std::uint8_t*>(slab.contents) + block.mOffset, cls, block.mSlab };
    }

    void BufferPool::release(const Range& range)
    {
        // A buffer of its own is released with its last reference; command buffers still using it retain it.
        if (range.mClass < 0 || range.mBuffer == nil)
            return;
        mPending.push_back(PendingBlock{ Block{ range.mSlab, range.mOffset }, range.mClass, mFrameNumber });
    }
}
