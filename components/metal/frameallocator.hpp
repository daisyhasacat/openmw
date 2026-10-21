#ifndef OPENMW_COMPONENTS_METAL_FRAMEALLOCATOR_H
#define OPENMW_COMPONENTS_METAL_FRAMEALLOCATOR_H

#import <Metal/Metal.h>

#include <array>
#include <cstddef>

namespace Metal
{
    constexpr std::size_t sMaxFramesInFlight = 3;

    /// Linear allocator for data the CPU writes once per frame, such as GUI vertices. Each frame in flight has its own
    /// buffer, which is reused only after the GPU has finished the frame that last used it.
    class FrameAllocator
    {
    public:
        struct Allocation
        {
            id<MTLBuffer> mBuffer = nil;
            NSUInteger mOffset = 0;
            void* mData = nullptr;
        };

        explicit FrameAllocator(id<MTLDevice> device);

        /// Must be called once the GPU is done with the previous use of frameIndex.
        void beginFrame(std::size_t frameIndex);

        Allocation allocate(std::size_t size);

    private:
        id<MTLDevice> mDevice;
        std::array<id<MTLBuffer>, sMaxFramesInFlight> mBuffers;
        std::size_t mFrameIndex = 0;
        std::size_t mOffset = 0;
        // Bytes requested this frame, including any that did not fit. Used to grow the buffer next time around.
        std::size_t mRequested = 0;
    };
}

#endif
