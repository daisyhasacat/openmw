#include "renderer.hpp"

#include <TargetConditionals.h>

#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include <dispatch/dispatch.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <stdexcept>
#include <vector>

#include <SDL_metal.h>

#include <osg/Image>

#include <osgViewer/Viewer>

#include <components/fx/canvas.hpp>
#include <components/settings/values.hpp>

#include "depth.hpp"
#include "frameallocator.hpp"
#include "guirenderer.hpp"
#include "postprocessrenderer.hpp"
#include "sceneenvironment.hpp"
#include "scenerenderer.hpp"
#include "shaderlibrary.hpp"
#include "texturecache.hpp"

namespace Metal
{
    namespace
    {
        constexpr MTLPixelFormat sDepthFormat = MTLPixelFormatDepth32Float;

        /// Copies the drawable texture into a CPU buffer and hands it to the callbacks once the GPU is done.
        void encodeCapture(id<MTLDevice> device, id<MTLCommandBuffer> commandBuffer, id<MTLTexture> texture,
            std::vector<Renderer::CaptureCallback> callbacks)
        {
            const NSUInteger width = texture.width;
            const NSUInteger height = texture.height;
            const NSUInteger bytesPerRow = width * 4;
            id<MTLBuffer> readback = [device newBufferWithLength:bytesPerRow * height
                                                         options:MTLResourceStorageModeShared];

            id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
            [blit copyFromTexture:texture
                             sourceSlice:0
                             sourceLevel:0
                            sourceOrigin:MTLOriginMake(0, 0, 0)
                              sourceSize:MTLSizeMake(width, height, 1)
                                toBuffer:readback
                       destinationOffset:0
                  destinationBytesPerRow:bytesPerRow
                destinationBytesPerImage:bytesPerRow * height];
            [blit endEncoding];

            [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer>) {
                osg::ref_ptr<osg::Image> image = new osg::Image;
                image->allocateImage(static_cast<int>(width), static_cast<int>(height), 1, GL_RGB, GL_UNSIGNED_BYTE);
                const auto* source = static_cast<const std::uint8_t*>(readback.contents);
                for (NSUInteger y = 0; y < height; ++y)
                {
                    // The drawable is BGRA with its top row first.
                    const std::uint8_t* sourceRow = source + (height - 1 - y) * bytesPerRow;
                    std::uint8_t* destinationRow = image->data(0, static_cast<unsigned>(y));
                    for (NSUInteger x = 0; x < width; ++x)
                    {
                        destinationRow[x * 3 + 0] = sourceRow[x * 4 + 2];
                        destinationRow[x * 3 + 1] = sourceRow[x * 4 + 1];
                        destinationRow[x * 3 + 2] = sourceRow[x * 4 + 0];
                    }
                }
                for (const Renderer::CaptureCallback& callback : callbacks)
                    callback(image);
            }];
        }
    }

    struct Renderer::Impl
    {
        SDL_Window* mWindow = nullptr;
        SDL_MetalView mView = nullptr;
        CAMetalLayer* mLayer = nil;
        id<MTLDevice> mDevice = nil;
        id<MTLCommandQueue> mQueue = nil;
        dispatch_semaphore_t mFramesInFlight = nil;
        std::size_t mFrameIndex = 0;

        std::unique_ptr<FrameAllocator> mAllocator;
        std::unique_ptr<TextureCache> mTextures;
        std::unique_ptr<GuiRenderer> mGui;
        std::unique_ptr<SceneRenderer> mScene;
        std::unique_ptr<PostProcessRenderer> mPostProcessing;
        double mLastReferenceTime = 0;
        float mResolutionScale = 1.0f;
        // With a resolution scale below 1, the scene is drawn here and stretched over the drawable.
        id<MTLTexture> mScaledColor = nil;
        // The GUI's depth at the drawable's size while the scene's depth is smaller.
        id<MTLTexture> mGuiDepth = nil;
        id<MTLRenderPipelineState> mPresentScaled = nil;
        // setOverlay's image: one texture per frame in flight and one being written
        id<MTLRenderPipelineState> mOverlayPipeline = nil;
        id<MTLTexture> mOverlays[sMaxFramesInFlight + 1] = {};
        std::size_t mOverlayIndex = 0;
        bool mOverlayVisible = false;
        bool mOverlayHasSubject = false;
        osg::Vec3f mOverlaySubject;
        SceneEnvironment mEnvironment;
        id<MTLTexture> mDepthTexture = nil;
        // With shader water the depth is kept past the first part of the pass; otherwise it is memoryless.
        bool mDepthStored = false;
        // The scene before shader water, which refracts it
        id<MTLTexture> mOpaqueColor = nil;
        id<MTLTexture> mOpaqueDepth = nil;

        FrameStatistics mStatistics;
        // Written by command buffer completion handlers, which run on another thread.
        std::atomic<double> mGpuTime{ 0 };
        // One visibility result per frame slot: whether any sample of the water surface passed the depth test
        id<MTLBuffer> mWaterVisibility = nil;
        // Completed frames in a row without a visible sample of the water surface
        std::atomic<unsigned> mWaterOccludedFrames{ 0 };

        std::vector<CaptureCallback> mCaptureRequests;
        std::vector<CaptureCallback> mSceneCaptureRequests;

        ~Impl()
        {
            // Let in-flight frames finish before their resources go away. This also restores the semaphore to its
            // initial count, which libdispatch requires when it is released.
            if (mFramesInFlight != nil)
            {
                for (std::size_t i = 0; i < sMaxFramesInFlight; ++i)
                    dispatch_semaphore_wait(mFramesInFlight, DISPATCH_TIME_FOREVER);
                for (std::size_t i = 0; i < sMaxFramesInFlight; ++i)
                    dispatch_semaphore_signal(mFramesInFlight);
            }
            if (mView != nullptr)
                SDL_Metal_DestroyView(mView);
        }
    };

    Renderer::Renderer(SDL_Window* window, const std::filesystem::path& shaderPath, bool vsync)
        : mImpl(std::make_unique<Impl>())
    {
        Impl& impl = *mImpl;
        impl.mWindow = window;

        impl.mDevice = MTLCreateSystemDefaultDevice();
        if (impl.mDevice == nil)
            throw std::runtime_error("No Metal device available");

        impl.mView = SDL_Metal_CreateView(window);
        if (impl.mView == nullptr)
            throw std::runtime_error(std::string("Failed to create Metal view: ") + SDL_GetError());

        impl.mLayer = (__bridge CAMetalLayer*)SDL_Metal_GetLayer(impl.mView);
        impl.mLayer.device = impl.mDevice;
        impl.mLayer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        impl.mLayer.framebufferOnly = YES;
        impl.mLayer.maximumDrawableCount = sMaxFramesInFlight;
#if TARGET_OS_OSX
        impl.mLayer.displaySyncEnabled = vsync;
#endif

        impl.mQueue = [impl.mDevice newCommandQueue];
        impl.mQueue.label = @"OpenMW";
        impl.mFramesInFlight = dispatch_semaphore_create(sMaxFramesInFlight);

        impl.mAllocator = std::make_unique<FrameAllocator>(impl.mDevice);
        impl.mTextures = std::make_unique<TextureCache>(impl.mDevice, impl.mQueue);
        id<MTLLibrary> library = loadShaderLibrary(impl.mDevice, shaderPath);
        impl.mGui = std::make_unique<GuiRenderer>(impl.mDevice, impl.mLayer.pixelFormat, sDepthFormat, library);
        impl.mScene = std::make_unique<SceneRenderer>(impl.mDevice, impl.mLayer.pixelFormat, sDepthFormat, library);
        impl.mPostProcessing = std::make_unique<PostProcessRenderer>(impl.mDevice, library, impl.mLayer.pixelFormat);

        MTLRenderPipelineDescriptor* present = [MTLRenderPipelineDescriptor new];
        present.label = @"Present scaled scene";
        present.vertexFunction = getShaderFunction(library, "postVertex", nil);
        present.fragmentFunction = getShaderFunction(library, "presentScaled", nil);
        present.colorAttachments[0].pixelFormat = impl.mLayer.pixelFormat;
        present.depthAttachmentPixelFormat = sDepthFormat;
        NSError* error = nil;
        impl.mPresentScaled = [impl.mDevice newRenderPipelineStateWithDescriptor:present error:&error];
        if (impl.mPresentScaled == nil)
            throw std::runtime_error(
                std::string("Failed to create scaled present pipeline: ") + error.localizedDescription.UTF8String);

        MTLRenderPipelineDescriptor* overlay = [MTLRenderPipelineDescriptor new];
        overlay.label = @"Overlay";
        overlay.vertexFunction = getShaderFunction(library, "postVertex", nil);
        overlay.fragmentFunction = getShaderFunction(library, "overlayFragment", nil);
        overlay.colorAttachments[0].pixelFormat = impl.mLayer.pixelFormat;
        overlay.colorAttachments[0].blendingEnabled = YES;
        overlay.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
        overlay.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
        overlay.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        overlay.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        impl.mOverlayPipeline = [impl.mDevice newRenderPipelineStateWithDescriptor:overlay error:&error];
        if (impl.mOverlayPipeline == nil)
            throw std::runtime_error(
                std::string("Failed to create overlay pipeline: ") + error.localizedDescription.UTF8String);
    }

    Renderer::~Renderer() = default;

    std::string Renderer::getDeviceName() const
    {
        return mImpl->mDevice.name.UTF8String;
    }

    osg::Vec2i Renderer::getDrawableSize() const
    {
        int width = 0;
        int height = 0;
#if TARGET_OS_IPHONE
        // SDL reports the layer's drawable size here, which renderFrame lowers when rendering at reduced resolution.
        SDL_GetWindowSizeInPixels(mImpl->mWindow, &width, &height);
#else
        SDL_Metal_GetDrawableSize(mImpl->mWindow, &width, &height);
#endif
        return osg::Vec2i(width, height);
    }

    osg::Vec2i Renderer::getSceneSize() const
    {
        osg::Vec2i size = getDrawableSize();
        if (mImpl->mResolutionScale < 1.0f)
            size = osg::Vec2i(std::max(1, static_cast<int>(size.x() * mImpl->mResolutionScale)),
                std::max(1, static_cast<int>(size.y() * mImpl->mResolutionScale)));
        return size;
    }

    void Renderer::setVSync(bool vsync)
    {
#if TARGET_OS_OSX
        mImpl->mLayer.displaySyncEnabled = vsync;
#endif
    }

    void Renderer::setResolutionScale(float scale)
    {
        mImpl->mResolutionScale = std::clamp(scale, 0.25f, 1.0f);
    }

    void Renderer::setSceneEnvironment(const SceneEnvironment& environment)
    {
        mImpl->mEnvironment = environment;
    }

    bool Renderer::isWaterOccluded() const
    {
        // Frames still in flight lag behind the view, so wait a little before trusting a run of occluded frames.
        constexpr unsigned occludedFrames = 8;
        return mImpl->mWaterOccludedFrames.load(std::memory_order_relaxed) >= occludedFrames;
    }

    FrameStatistics Renderer::getFrameStatistics() const
    {
        FrameStatistics statistics = mImpl->mStatistics;
        statistics.mGpuTime = mImpl->mGpuTime.load(std::memory_order_relaxed);
        return statistics;
    }

    void Renderer::requestCapture(CaptureCallback callback, bool includeGui)
    {
        // Drawables can only be read back when they are not framebuffer-only. Leave that off from now on, rather
        // than recreating the drawable pool for every capture.
        mImpl->mLayer.framebufferOnly = NO;
        (includeGui ? mImpl->mCaptureRequests : mImpl->mSceneCaptureRequests).push_back(std::move(callback));
    }

    void Renderer::setOverlay(
        const void* pixels, unsigned width, unsigned height, std::size_t bytesPerRow, const osg::Vec3f* subject)
    {
        Impl& impl = *mImpl;
        if (pixels == nullptr || width == 0 || height == 0)
        {
            impl.mOverlayVisible = false;
            return;
        }
        // The texture after the one drawn last: the frames in flight read the others.
        const std::size_t index = (impl.mOverlayIndex + 1) % std::size(impl.mOverlays);
        __strong id<MTLTexture>& texture = impl.mOverlays[index];
        if (texture == nil || texture.width != width || texture.height != height)
        {
            MTLTextureDescriptor* descriptor =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                   width:width
                                                                  height:height
                                                               mipmapped:NO];
            descriptor.usage = MTLTextureUsageShaderRead;
            texture = [impl.mDevice newTextureWithDescriptor:descriptor];
            texture.label = @"Overlay";
        }
        [texture replaceRegion:MTLRegionMake2D(0, 0, width, height)
                   mipmapLevel:0
                     withBytes:pixels
                   bytesPerRow:bytesPerRow];
        impl.mOverlayIndex = index;
        impl.mOverlayVisible = true;
        impl.mOverlayHasSubject = subject != nullptr;
        if (subject != nullptr)
            impl.mOverlaySubject = *subject;
    }

    void Renderer::renderFrame(osgViewer::Viewer& viewer)
    {
        Impl& impl = *mImpl;

        @autoreleasepool
        {
            const osg::Vec2i screenSize = getDrawableSize();
            if (screenSize.x() <= 0 || screenSize.y() <= 0)
                return;
            // The scene's size, which is smaller than the screen when rendering at a reduced resolution. The GUI is
            // always drawn at the screen's size.
            const osg::Vec2i size = getSceneSize();
            const bool scaled = size != screenSize;

            const CGSize drawableSize = CGSizeMake(screenSize.x(), screenSize.y());
            if (!CGSizeEqualToSize(impl.mLayer.drawableSize, drawableSize))
                impl.mLayer.drawableSize = drawableSize;

            // Culling needs no GPU resources, so do it before waiting for a frame slot.
            const auto cullStart = std::chrono::steady_clock::now();
            impl.mScene->cull(viewer);
            impl.mStatistics.mCullTime
                = std::chrono::duration<double>(std::chrono::steady_clock::now() - cullStart).count();

            // Post-processing draws the scene into its own targets and reads the depth. Shader water samples copies
            // of the scene's color and depth, taken partway through the pass. Otherwise the depth stays on the GPU.
            const Fx::Canvas* canvas = impl.mScene->getPostProcessingCanvas();
            const bool postProcessing = PostProcessRenderer::isActive(canvas);
            const bool shaderWater = Settings::water().mShader;
            // The overlay compares its subject's depth with the scene's, so the scene's depth must be readable.
            const bool overlayDepth = impl.mOverlayVisible;
            const bool keepDepth = shaderWater || postProcessing || overlayDepth;
            if (shaderWater)
                impl.mLayer.framebufferOnly = NO;
            if (impl.mDepthTexture == nil || impl.mDepthTexture.width != static_cast<NSUInteger>(size.x())
                || impl.mDepthTexture.height != static_cast<NSUInteger>(size.y()) || impl.mDepthStored != keepDepth)
            {
                MTLTextureDescriptor* descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:sDepthFormat
                                                                                                      width:size.x()
                                                                                                     height:size.y()
                                                                                                  mipmapped:NO];
                descriptor.usage = keepDepth ? MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead
                                             : MTLTextureUsageRenderTarget;
                descriptor.storageMode = keepDepth ? MTLStorageModePrivate : MTLStorageModeMemoryless;
                impl.mDepthTexture = [impl.mDevice newTextureWithDescriptor:descriptor];
                impl.mDepthTexture.label = @"Depth";
                impl.mDepthStored = keepDepth;
            }

            dispatch_semaphore_wait(impl.mFramesInFlight, DISPATCH_TIME_FOREVER);
            const auto encodeStart = std::chrono::steady_clock::now();

            id<CAMetalDrawable> drawable = [impl.mLayer nextDrawable];
            if (drawable == nil)
            {
                dispatch_semaphore_signal(impl.mFramesInFlight);
                return;
            }

            impl.mFrameIndex = (impl.mFrameIndex + 1) % sMaxFramesInFlight;
            impl.mAllocator->beginFrame(impl.mFrameIndex);
            impl.mTextures->collectGarbage();

            id<MTLCommandBuffer> commandBuffer = [impl.mQueue commandBuffer];
            commandBuffer.label = @"Frame";

            const double referenceTime = viewer.getFrameStamp()->getReferenceTime();
            const double frameDuration = impl.mLastReferenceTime > 0 ? referenceTime - impl.mLastReferenceTime : 0;
            impl.mLastReferenceTime = referenceTime;
            impl.mScene->beginFrame(viewer.getFrameStamp()->getFrameNumber(),
                viewer.getFrameStamp()->getSimulationTime(), impl.mEnvironment, viewer.getCamera()->getViewMatrix());
            impl.mScene->renderCompositeMaps(commandBuffer, *impl.mAllocator, *impl.mTextures);
            impl.mScene->renderRipples(commandBuffer, *impl.mAllocator, *impl.mTextures);
            impl.mScene->renderPreRenderStages(commandBuffer, *impl.mAllocator, *impl.mTextures);

            const unsigned width = static_cast<unsigned>(size.x());
            const unsigned height = static_cast<unsigned>(size.y());
            const auto makeScreenTarget = [&](__strong id<MTLTexture>& target, MTLPixelFormat format,
                                              unsigned targetWidth, unsigned targetHeight, MTLTextureUsage usage,
                                              MTLStorageMode storage, NSString* label) {
                if (target != nil && target.width == targetWidth && target.height == targetHeight)
                    return;
                MTLTextureDescriptor* descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                                      width:targetWidth
                                                                                                     height:targetHeight
                                                                                                  mipmapped:NO];
                descriptor.usage = usage;
                descriptor.storageMode = storage;
                target = [impl.mDevice newTextureWithDescriptor:descriptor];
                target.label = label;
            };
            // Where the finished scene goes before the GUI is drawn over it.
            id<MTLTexture> sceneTarget = drawable.texture;
            if (scaled)
            {
                makeScreenTarget(impl.mScaledColor, impl.mLayer.pixelFormat, width, height,
                    MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, MTLStorageModePrivate, @"Scaled scene");
                makeScreenTarget(impl.mGuiDepth, sDepthFormat, static_cast<unsigned>(screenSize.x()),
                    static_cast<unsigned>(screenSize.y()), MTLTextureUsageRenderTarget, MTLStorageModeMemoryless,
                    @"GUI depth");
                sceneTarget = impl.mScaledColor;
            }
            else
            {
                impl.mScaledColor = nil;
                impl.mGuiDepth = nil;
            }
            const bool normals = postProcessing && canvas->getNormals();
            id<MTLTexture> sceneColor = postProcessing ? impl.mPostProcessing->getSceneColor(width, height) : sceneTarget;
            // Drawables vended before framebufferOnly was cleared cannot be read; those requests wait a frame.
            const bool readable = !drawable.texture.framebufferOnly;
            const bool captureWater = shaderWater && (readable || postProcessing || scaled);

            osg::Camera* camera = viewer.getCamera();
            const osg::Vec4 clearColor = camera->getClearColor();
            MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = sceneColor;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            pass.colorAttachments[0].clearColor
                = MTLClearColorMake(clearColor.r(), clearColor.g(), clearColor.b(), 1.0);
            if (normals)
            {
                pass.colorAttachments[1].texture = impl.mPostProcessing->getSceneNormals(width, height);
                pass.colorAttachments[1].loadAction = MTLLoadActionClear;
                pass.colorAttachments[1].storeAction = MTLStoreActionStore;
                pass.colorAttachments[1].clearColor = MTLClearColorMake(0.5, 0.5, 1.0, 0.0);
            }
            pass.depthAttachment.texture = impl.mDepthTexture;
            pass.depthAttachment.loadAction = MTLLoadActionClear;
            // Water only needs the depth stored across a pass split, which may not happen in this view.
            pass.depthAttachment.storeAction = postProcessing || overlayDepth ? MTLStoreActionStore
                : captureWater                                ? MTLStoreActionUnknown
                                                              : MTLStoreActionDontCare;
            pass.depthAttachment.clearDepth = 1.0 - camera->getClearDepth();

            const MTLViewport viewport{ 0, 0, static_cast<double>(size.x()), static_cast<double>(size.y()), 0, 1 };

            if (impl.mWaterVisibility == nil)
                impl.mWaterVisibility = [impl.mDevice newBufferWithLength:sMaxFramesInFlight * sizeof(std::uint64_t)
                                                                  options:MTLResourceStorageModeShared];
            // The GPU finished with this frame slot's result before the slot was handed out again.
            const NSUInteger waterVisibilityOffset = impl.mFrameIndex * sizeof(std::uint64_t);
            auto* waterVisibility = reinterpret_cast<std::uint64_t*>(
                static_cast<std::uint8_t*>(impl.mWaterVisibility.contents) + waterVisibilityOffset);
            *waterVisibility = 0;
            pass.visibilityResultBuffer = impl.mWaterVisibility;
            impl.mScene->setWaterVisibilityOffset(waterVisibilityOffset);

            id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:pass];
            [encoder setViewport:viewport];

            SceneRenderer::OpaqueCapture captureOpaque;
            if (captureWater)
                captureOpaque = [&](__strong id<MTLTexture>& color, __strong id<MTLTexture>& depth) {
                    if (!postProcessing)
                        [encoder setDepthStoreAction:MTLStoreActionStore];
                    [encoder endEncoding];
                    const auto makeCopyTarget = [&](__strong id<MTLTexture>& target, MTLPixelFormat format,
                                                    NSString* label) {
                        if (target != nil && target.width == sceneColor.width && target.height == sceneColor.height
                            && target.pixelFormat == format)
                            return;
                        MTLTextureDescriptor* descriptor =
                            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                               width:sceneColor.width
                                                                              height:sceneColor.height
                                                                           mipmapped:NO];
                        descriptor.usage = MTLTextureUsageShaderRead;
                        descriptor.storageMode = MTLStorageModePrivate;
                        target = [impl.mDevice newTextureWithDescriptor:descriptor];
                        target.label = label;
                    };
                    makeCopyTarget(impl.mOpaqueColor, sceneColor.pixelFormat, @"Opaque scene color");
                    makeCopyTarget(impl.mOpaqueDepth, sDepthFormat, @"Opaque scene depth");

                    id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
                    [blit copyFromTexture:sceneColor toTexture:impl.mOpaqueColor];
                    [blit copyFromTexture:impl.mDepthTexture toTexture:impl.mOpaqueDepth];
                    [blit endEncoding];

                    pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
                    pass.colorAttachments[1].loadAction = MTLLoadActionLoad;
                    pass.depthAttachment.loadAction = MTLLoadActionLoad;
                    id<MTLRenderCommandEncoder> next = [commandBuffer renderCommandEncoderWithDescriptor:pass];
                    [next setViewport:viewport];
                    color = impl.mOpaqueColor;
                    depth = impl.mOpaqueDepth;
                    return next;
                };
            impl.mStatistics.mDrawCalls = impl.mScene->draw(encoder, *impl.mAllocator, *impl.mTextures, captureOpaque,
                normals ? PostProcessRenderer::sNormalsFormat : MTLPixelFormatInvalid, &viewport);
            if (captureWater && !postProcessing)
                [encoder setDepthStoreAction:overlayDepth ? MTLStoreActionStore : MTLStoreActionDontCare];

            // The GUI goes onto the screen in its own pass after post-processing, and after a screenshot of the scene.
            MTLRenderPassDescriptor* guiPass = [MTLRenderPassDescriptor renderPassDescriptor];
            guiPass.colorAttachments[0].texture = drawable.texture;
            guiPass.colorAttachments[0].loadAction = MTLLoadActionLoad;
            guiPass.colorAttachments[0].storeAction = MTLStoreActionStore;
            guiPass.depthAttachment.texture = scaled ? impl.mGuiDepth : impl.mDepthTexture;
            guiPass.depthAttachment.loadAction = MTLLoadActionClear;
            guiPass.depthAttachment.storeAction = MTLStoreActionDontCare;
            const MTLViewport screenViewport{ 0, 0, static_cast<double>(screenSize.x()),
                static_cast<double>(screenSize.y()), 0, 1 };
            const auto beginGuiPass = [&] {
                encoder = [commandBuffer renderCommandEncoderWithDescriptor:guiPass];
                [encoder setViewport:screenViewport];
                guiPass.colorAttachments[0].loadAction = MTLLoadActionLoad;
            };
            if (postProcessing || scaled)
            {
                [encoder endEncoding];
                if (postProcessing)
                    impl.mPostProcessing->render(
                        *canvas, commandBuffer, impl.mDepthTexture, sceneTarget, frameDuration, *impl.mTextures);
                if (scaled)
                    guiPass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                beginGuiPass();
                if (scaled)
                {
                    const float inverseScreenSize[2] = { 1.0f / screenSize.x(), 1.0f / screenSize.y() };
                    [encoder pushDebugGroup:@"Present scaled scene"];
                    [encoder setRenderPipelineState:impl.mPresentScaled];
                    [encoder setFragmentTexture:sceneTarget atIndex:0];
                    [encoder setFragmentBytes:&inverseScreenSize length:sizeof(inverseScreenSize) atIndex:0];
                    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [encoder popDebugGroup];
                }
            }
            if (impl.mOverlayVisible)
            {
                // In a pass of its own without depth, since it reads the scene's depth, which the GUI pass clears.
                [encoder endEncoding];
                MTLRenderPassDescriptor* overlayPass = [MTLRenderPassDescriptor renderPassDescriptor];
                overlayPass.colorAttachments[0].texture = drawable.texture;
                overlayPass.colorAttachments[0].loadAction = MTLLoadActionLoad;
                overlayPass.colorAttachments[0].storeAction = MTLStoreActionStore;
                encoder = [commandBuffer renderCommandEncoderWithDescriptor:overlayPass];
                [encoder setViewport:screenViewport];

                struct
                {
                    float mInverseTargetSize[2];
                    float mDepth;
                    float mPadding;
                } params{ { 1.0f / screenSize.x(), 1.0f / screenSize.y() }, 0.0f, 0.0f };
                if (impl.mOverlayHasSubject)
                {
                    // The subject's depth as the scene pass wrote it: the camera's projection, reversed.
                    const osg::Vec4d clip = osg::Vec4d(impl.mOverlaySubject, 1.0) * camera->getViewMatrix()
                        * reverseDepthProjection(camera->getProjectionMatrix());
                    if (clip.w() > 0)
                        params.mDepth = static_cast<float>(std::clamp(clip.z() / clip.w(), 0.0, 1.0));
                }
                [encoder pushDebugGroup:@"Overlay"];
                [encoder setRenderPipelineState:impl.mOverlayPipeline];
                [encoder setFragmentTexture:impl.mOverlays[impl.mOverlayIndex] atIndex:0];
                [encoder setFragmentTexture:impl.mDepthTexture atIndex:1];
                [encoder setFragmentBytes:&params length:sizeof(params) atIndex:0];
                [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [encoder popDebugGroup];
                [encoder endEncoding];
                beginGuiPass();
            }
            if (readable && !impl.mSceneCaptureRequests.empty())
            {
                // Read the scene back before the GUI covers it.
                [encoder endEncoding];
                encodeCapture(impl.mDevice, commandBuffer, drawable.texture, std::move(impl.mSceneCaptureRequests));
                impl.mSceneCaptureRequests.clear();
                beginGuiPass();
            }
            impl.mGui->draw(encoder, *impl.mAllocator, *impl.mTextures, static_cast<unsigned>(screenSize.x()),
                static_cast<unsigned>(screenSize.y()));
            [encoder endEncoding];

            if (readable && !impl.mCaptureRequests.empty())
            {
                encodeCapture(impl.mDevice, commandBuffer, drawable.texture, std::move(impl.mCaptureRequests));
                impl.mCaptureRequests.clear();
            }

            impl.mTextures->flushMipmapGeneration();

            [commandBuffer presentDrawable:drawable];
            dispatch_semaphore_t framesInFlight = impl.mFramesInFlight;
            std::atomic<double>* gpuTime = &impl.mGpuTime;
            std::atomic<unsigned>* waterOccludedFrames = &impl.mWaterOccludedFrames;
            const bool waterDrawn = impl.mScene->hasDrawnWater();
            [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> completed) {
                gpuTime->store(completed.GPUEndTime - completed.GPUStartTime, std::memory_order_relaxed);
                // Read before the slot is released for reuse.
                if (!waterDrawn || *waterVisibility == 0)
                    waterOccludedFrames->fetch_add(1, std::memory_order_relaxed);
                else
                    waterOccludedFrames->store(0, std::memory_order_relaxed);
                dispatch_semaphore_signal(framesInFlight);
            }];
            [commandBuffer commit];

            impl.mStatistics.mTextures = impl.mTextures->getNumTextures();
            impl.mStatistics.mPipelines = impl.mScene->getNumPipelines();
            impl.mStatistics.mEncodeTime
                = std::chrono::duration<double>(std::chrono::steady_clock::now() - encodeStart).count();
        }
    }
}
