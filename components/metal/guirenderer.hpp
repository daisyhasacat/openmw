#ifndef OPENMW_COMPONENTS_METAL_GUIRENDERER_H
#define OPENMW_COMPONENTS_METAL_GUIRENDERER_H

#import <Metal/Metal.h>

#include <filesystem>
#include <map>
#include <tuple>

namespace osg
{
    class StateSet;
}

namespace Metal
{
    class FrameAllocator;
    class TextureCache;

    /// Draws the MyGUI layer, using the batches MyGUIPlatform::RenderManager collects each frame.
    class GuiRenderer
    {
    public:
        GuiRenderer(id<MTLDevice> device, MTLPixelFormat colorFormat, MTLPixelFormat depthFormat,
            const std::filesystem::path& shaderPath);

        void draw(id<MTLRenderCommandEncoder> encoder, FrameAllocator& allocator, TextureCache& textures,
            unsigned width, unsigned height);

    private:
        // GL blend factors: source RGB, destination RGB, source alpha, destination alpha.
        using BlendKey = std::tuple<unsigned, unsigned, unsigned, unsigned>;

        static BlendKey getBlendKey(const osg::StateSet* stateSet);

        id<MTLRenderPipelineState> getPipeline(const BlendKey& key);

        id<MTLDevice> mDevice;
        MTLPixelFormat mColorFormat;
        MTLPixelFormat mDepthFormat;
        id<MTLDepthStencilState> mDepthState;
        id<MTLFunction> mVertexFunction;
        id<MTLFunction> mFragmentFunction;
        std::map<BlendKey, id<MTLRenderPipelineState>> mPipelines;
    };
}

#endif
