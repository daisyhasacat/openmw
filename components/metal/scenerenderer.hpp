#ifndef OPENMW_COMPONENTS_METAL_SCENERENDERER_H
#define OPENMW_COMPONENTS_METAL_SCENERENDERER_H

#import <Metal/Metal.h>

#include <array>
#include <filesystem>
#include <map>
#include <memory>
#include <unordered_map>

#include <osg/Matrixf>
#include <osg/RenderInfo>
#include <osg/ref_ptr>

namespace osg
{
    class Geometry;
    class Program;
    class StateSet;
    class Texture;
    class BlendFunc;
    class Depth;
    class CullFace;
    class AlphaFunc;
    class ColorMask;
    class Uniform;
}

namespace SceneUtil
{
    class Material;
}

namespace osgUtil
{
    class CullVisitor;
    class RenderBin;
    class RenderLeaf;
    class RenderStage;
    class StateGraph;
}

namespace osgViewer
{
    class Viewer;
}

namespace Metal
{
    class FrameAllocator;
    class GeometryCache;
    class TextureCache;
    struct SceneEnvironment;

    /// Draws the viewer's 3D scene: runs OSG's cull traversal, then turns each render leaf into a Metal draw call.
    /// Render-to-texture cameras and custom drawables, such as particle systems, are not drawn yet.
    class SceneRenderer
    {
    public:
        SceneRenderer(id<MTLDevice> device, MTLPixelFormat colorFormat, MTLPixelFormat depthFormat,
            const std::filesystem::path& shaderPath);
        ~SceneRenderer();

        void cull(osgViewer::Viewer& viewer);

        /// Returns the number of draw calls issued.
        unsigned draw(id<MTLRenderCommandEncoder> encoder, FrameAllocator& allocator, TextureCache& textures,
            const SceneEnvironment& environment, const osg::Matrixd& viewMatrix, unsigned frameNumber);

        std::size_t getNumPipelines() const { return mPipelines.size(); }

    private:
        enum class ShaderKind
        {
            Lit,
            Unlit,
            Sky,
            Water,
        };

        template <class T>
        struct Slot
        {
            const T* mValue = nullptr;
            unsigned mOverride = 0;
        };

        struct ModeSlot
        {
            bool mEnabled = false;
            unsigned mOverride = 0;
        };

        /// The OSG state a render leaf is drawn with, accumulated along its state graph path.
        struct ResolvedState
        {
            Slot<osg::Texture> mDiffuseMap;
            Slot<osg::Texture> mBlendMap;
            Slot<osg::Program> mProgram;
            Slot<SceneUtil::Material> mMaterial;
            Slot<osg::BlendFunc> mBlendFunc;
            Slot<osg::Depth> mDepth;
            Slot<osg::CullFace> mCullFace;
            Slot<osg::AlphaFunc> mAlphaFunc;
            Slot<osg::ColorMask> mColorMask;
            Slot<osg::Uniform> mDiffuseTexMatrix;
            Slot<osg::Uniform> mBlendMapTexMatrix;
            Slot<osg::Uniform> mSkyPass;
            Slot<osg::Uniform> mSkyColor;
            Slot<osg::Uniform> mSkyOpacity;
            Slot<osg::Uniform> mMoonBlend;
            Slot<osg::Uniform> mAtmosphereFade;
            ModeSlot mBlend;
            ModeSlot mDepthTest;
            ModeSlot mCullFaceMode;
        };

        struct VertexAttributeKey
        {
            MTLVertexFormat mFormat = MTLVertexFormatInvalid;
            unsigned mStride = 0;
            bool mConstant = false;

            auto operator<=>(const VertexAttributeKey&) const = default;
        };

        struct PipelineKey
        {
            std::array<VertexAttributeKey, 4> mAttributes;
            bool mBlend = false;
            unsigned mSource = 0;
            unsigned mDestination = 0;
            unsigned mSourceAlpha = 0;
            unsigned mDestinationAlpha = 0;
            unsigned mColorMask = 0xf;

            auto operator<=>(const PipelineKey&) const = default;
        };

        struct DrawContext;

        const ResolvedState& resolve(const osgUtil::StateGraph& graph);
        ShaderKind getShaderKind(const osg::Program* program);
        id<MTLRenderPipelineState> getPipeline(const PipelineKey& key);
        id<MTLDepthStencilState> getDepthState(unsigned function, bool write);

        void drawBin(const osgUtil::RenderBin& bin, DrawContext& context);
        void drawLeaf(const osgUtil::RenderLeaf& leaf, DrawContext& context);

        id<MTLDevice> mDevice;
        MTLPixelFormat mColorFormat;
        MTLPixelFormat mDepthFormat;
        id<MTLFunction> mVertexFunction;
        id<MTLFunction> mFragmentFunction;
        id<MTLBuffer> mDefaultAttributes;

        osg::ref_ptr<osgUtil::CullVisitor> mCullVisitor;
        osg::ref_ptr<osgUtil::StateGraph> mStateGraph;
        osg::ref_ptr<osgUtil::RenderStage> mRenderStage;
        osg::RenderInfo mRenderInfo;

        std::unique_ptr<GeometryCache> mGeometry;
        std::unordered_map<const osgUtil::StateGraph*, ResolvedState> mResolvedStates;
        std::unordered_map<const osg::Program*, ShaderKind> mShaderKinds;
        std::map<PipelineKey, id<MTLRenderPipelineState>> mPipelines;
        std::map<std::pair<unsigned, bool>, id<MTLDepthStencilState>> mDepthStates;
    };
}

#endif
