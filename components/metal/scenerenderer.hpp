#ifndef OPENMW_COMPONENTS_METAL_SCENERENDERER_H
#define OPENMW_COMPONENTS_METAL_SCENERENDERER_H

#import <Metal/Metal.h>

#include <array>
#include <cstdint>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <string>
#include <tuple>
#include <unordered_map>
#include <vector>

#include <osg/Matrixd>
#include <osg/RenderInfo>
#include <osg/Vec4f>
#include <osg/observer_ptr>
#include <osg/ref_ptr>

#include "geometrycache.hpp"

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
    class FrontFace;
    class Point;
    class PolygonOffset;
    class Uniform;
}

namespace osgParticle
{
    class ParticleSystem;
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

namespace SceneUtil
{
    class Material;
    class RippleSimulation;
    class TextureType;
    class ViewPointLights;
}

namespace Fx
{
    class Canvas;
}

namespace Terrain
{
    class CompositeMap;
    class CompositeMapRenderer;
}

namespace Metal
{
    class FrameAllocator;
    class TextureCache;
    struct SceneEnvironment;

    /// Draws the viewer's 3D scene: runs OSG's cull traversal, then turns each render leaf into a Metal draw call.
    /// Geometry, particle systems, terrain composite maps and render-to-texture cameras with a color attachment are
    /// drawn. Depth-only cameras, such as shadow maps, are not yet.
    class SceneRenderer
    {
    public:
        SceneRenderer(
            id<MTLDevice> device, MTLPixelFormat colorFormat, MTLPixelFormat depthFormat, id<MTLLibrary> library);
        ~SceneRenderer();

        void cull(osgViewer::Viewer& viewer);

        /// Sets this frame's lighting and fog. viewMatrix is the main camera's.
        void beginFrame(unsigned frameNumber, double simulationTime, const SceneEnvironment& environment,
            const osg::Matrixd& viewMatrix);

        /// Advances the water ripple simulations culled this frame. Call before draw.
        void renderRipples(id<MTLCommandBuffer> commandBuffer, FrameAllocator& allocator, TextureCache& textures);

        /// Renders the terrain composite maps due this frame, each in its own render pass. Call before draw.
        void renderCompositeMaps(id<MTLCommandBuffer> commandBuffer, FrameAllocator& allocator, TextureCache& textures);

        /// Renders the culled render-to-texture cameras (PRE_RENDER render stages). Call before draw.
        void renderPreRenderStages(
            id<MTLCommandBuffer> commandBuffer, FrameAllocator& allocator, TextureCache& textures);

        /// Ends the scene's render pass, copies its color and depth into color and depth, and returns an encoder that
        /// continues the pass. Shader water samples the copies before the surface and near-side transparency are drawn.
        using OpaqueCapture = std::function<id<MTLRenderCommandEncoder>(
            __strong id<MTLTexture>& color, __strong id<MTLTexture>& depth)>;

        /// Draws the culled scene. Returns the number of draw calls issued. The scene's pass is split with
        /// captureOpaque, if given, before the first shader water draw; encoder is then the continuing encoder.
        /// viewport is the pass's viewport; with it, the first-person bin draws in front of the scene.
        unsigned draw(__strong id<MTLRenderCommandEncoder>& encoder, FrameAllocator& allocator, TextureCache& textures,
            const OpaqueCapture& captureOpaque = {}, MTLPixelFormat normalsFormat = MTLPixelFormatInvalid,
            const MTLViewport* viewport = nullptr);

        /// Where draw records whether any sample of the water surface passes the depth test, in the pass's visibility
        /// result buffer; none disables it.
        void setWaterVisibilityOffset(std::optional<NSUInteger> offset) { mWaterVisibilityOffset = offset; }
        /// Whether the last draw drew the water surface.
        bool hasDrawnWater() const { return mWaterDrawn; }

        /// The post-processing canvas culled this frame, if any.
        const Fx::Canvas* getPostProcessingCanvas() const;

        std::size_t getNumPipelines() const { return mPipelines.size(); }

    private:
        enum class ShaderKind
        {
            Lit,
            Terrain,
            Unlit,
            Sky,
            Water,
            TerrainComposite,
            GlobalMap,
            Portal,
            // The shadow casting program the shadow technique overrides casters with
            ShadowCast,
        };

        // The uniforms the renderer reads, identified by name once per distinct name
        enum class UniformName : std::uint8_t
        {
            None,
            PortalEnvironment,
            PortalExitPlane,
            PortalBodyPlane,
            SunPosition,
            SunDiffuse,
            SunAmbient,
            SunSpecular,
            FogEnd,
            TexMatrix,
            ShadowTextureUnit,
            ShadowSpaceMatrix,
            ValidRegionMatrix,
            MaximumShadowMapDistance,
            ShadowFadeStart,
            UseDiffuseMapForShadowAlpha,
            WaterSurface,
            AlphaTestShadows,
            EnvMapColor,
            BumpMapMatrix,
            EnvMapLumaBias,
            Alpha,
            ActorFade,
            NodePosition,
            PlayerPosition,
            RainIntensity,
            AlphaRef,
            SkyPass,
            SkyColor,
            SkyOpacity,
            MoonBlend,
            AtmosphereFade,
        };

        struct UniformKey
        {
            UniformName mName = UniformName::None;
            // The element of an indexed uniform such as texMat<unit>
            std::uint8_t mIndex = 0;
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

        // Texture units the renderer reads: objects.frag's maps use units 0 to 7, and shared textures such as shadow
        // maps are reserved from the top of the 16 the engine assumes.
        static constexpr std::size_t sNumTextureUnits = 16;
        static constexpr std::size_t sNumMaterialUnits = 8;
        // As MetalMaxShadowMaps
        static constexpr std::size_t sMaxShadowMaps = 8;
        // As MetalNumMapSlots in files/shaders/metal/shaderinterface.h
        static constexpr std::size_t sNumMapSlots = 8;

        /// Which texture units feed the world shaders' textures.
        struct MaterialBinding
        {
            // MetalMaterialMap bits
            std::uint32_t mMaps = 0;
            int mDiffuseUnit = 0;
            // Terrain, the global map and the sky read a second texture as a blend map or mask.
            int mBlendMapUnit = -1;
            std::array<int, sNumMapSlots> mMapUnits{ -1, -1, -1, -1, -1, -1, -1, -1 };
            int mEnvUnit = -1;
        };

        /// The OSG state a draw uses, accumulated along its state graph path.
        struct ResolvedState
        {
            std::array<Slot<osg::Texture>, sNumTextureUnits> mTextures;
            std::array<Slot<SceneUtil::TextureType>, sNumMaterialUnits> mTextureTypes;
            // The texMat<unit> uniforms
            std::array<Slot<osg::Uniform>, sNumMaterialUnits> mTexMatrices;
            // Shadow receiving: the shadowTexture<i> unit uniforms and the shadowSpaceMatrix<i> and
            // validRegionMatrix<i> uniforms
            std::array<Slot<osg::Uniform>, sMaxShadowMaps> mShadowTextureUnits;
            std::array<Slot<osg::Uniform>, sMaxShadowMaps> mShadowSpaceMatrices;
            std::array<Slot<osg::Uniform>, sMaxShadowMaps> mValidRegionMatrices;
            Slot<osg::Uniform> mMaximumShadowMapDistance;
            Slot<osg::Uniform> mShadowFadeStart;
            // Shadow casting
            Slot<osg::Uniform> mUseDiffuseMapForShadowAlpha;
            Slot<osg::Uniform> mAlphaTestShadows;
            Slot<osg::PolygonOffset> mPolygonOffset;
            Slot<osg::Program> mProgram;
            Slot<SceneUtil::Material> mMaterial;
            Slot<osg::BlendFunc> mBlendFunc;
            Slot<osg::Depth> mDepth;
            Slot<osg::CullFace> mCullFace;
            Slot<osg::AlphaFunc> mAlphaFunc;
            Slot<osg::ColorMask> mColorMask;
            Slot<osg::FrontFace> mFrontFace;
            Slot<osg::Point> mPoint;
            // The ShaderVisitor's alpha test threshold, which a Shader::RemovedAlphaFunc leaves out
            Slot<osg::Uniform> mAlphaRef;
            Slot<osg::Uniform> mSkyPass;
            Slot<osg::Uniform> mSkyColor;
            Slot<osg::Uniform> mSkyOpacity;
            Slot<osg::Uniform> mMoonBlend;
            Slot<osg::Uniform> mAtmosphereFade;
            Slot<osg::Uniform> mPortalExitPlane;
            Slot<osg::Uniform> mPortalBodyPlane;
            std::array<Slot<osg::Uniform>, 5> mPortalEnvironment;
            // The sun uniforms a LightManager pushes, or an override such as the local map's
            Slot<osg::Uniform> mSunPosition;
            Slot<osg::Uniform> mSunDiffuse;
            Slot<osg::Uniform> mSunAmbient;
            Slot<osg::Uniform> mSunSpecular;
            Slot<osg::Uniform> mEnvMapColor;
            Slot<osg::Uniform> mBumpMapMatrix;
            Slot<osg::Uniform> mEnvMapLumaBias;
            // Animation fading and transparency
            Slot<osg::Uniform> mAlpha;
            Slot<osg::Uniform> mActorFade;
            Slot<osg::Uniform> mWaterSurface;
            // Shader water
            Slot<osg::Uniform> mNodePosition;
            Slot<osg::Uniform> mPlayerPosition;
            Slot<osg::Uniform> mRainIntensity;
            // Read to honor SceneUtil::disableFog
            Slot<osg::Uniform> mFogEnd;
            // From the StateSet user data a LightManager pushes
            const SceneUtil::ViewPointLights* mPointLights = nullptr;
            ModeSlot mBlend;
            ModeSlot mDepthTest;
            ModeSlot mCullFaceMode;
            // Clipping by the render stage's osg::ClipNode plane, as for water reflections
            ModeSlot mClipPlane0;
            ModeSlot mPolygonOffsetFill;
            ModeSlot mDepthClamp;
            // Derived from the above once the whole path is applied, by finishState
            ShaderKind mKind = ShaderKind::Lit;
            MaterialBinding mBinding;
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
            std::array<VertexAttributeKey, 10> mAttributes;
            MTLPixelFormat mColorFormat = MTLPixelFormatInvalid;
            MTLPixelFormat mDepthFormat = MTLPixelFormatInvalid;
            bool mBlend = false;
            unsigned mSource = 0;
            unsigned mDestination = 0;
            unsigned mSourceAlpha = 0;
            unsigned mDestinationAlpha = 0;
            unsigned mColorMask = 0xf;
            // Shader variant; see the function constants in files/shaders/metal/shaderinterface.h.
            bool mAlphaTest = false;
            bool mClipPlanes = false;
            int mShaderMode = 0;
            bool mLit = false;
            bool mPointLights = false;
            // The geometry draws points, so the vertex function writes a point size.
            bool mPoints = false;
            // The vertex function skins the vertices with the bone palette.
            bool mSkinned = false;
            std::uint32_t mMaps = 0;
            // Texture coordinate channels in the vertex data, 2 to 4
            int mUVChannels = 2;
            int mShadowMaps = 0;
            // A second color attachment receiving view-space normals, for post-processing
            MTLPixelFormat mNormalsFormat = MTLPixelFormatInvalid;

            auto operator<=>(const PipelineKey&) const = default;
        };

        struct FrameParameters
        {
            osg::Vec4f mSunDirection;
            osg::Vec4f mSunDiffuse;
            osg::Vec4f mSunAmbient;
            osg::Vec4f mFogColor;
            osg::Vec4f mFogRange;
        };

        /// Point lights binned into view clusters for one light list seen through one projection.
        struct LightClusters
        {
            bool mValid = false;
            BufferRange mLights;
            BufferRange mGrid;
            BufferRange mIndices;
            // See ClusterUniforms in files/shaders/metal/shaderinterface.h.
            osg::Vec4f mDepthParams;
        };

        struct DrawContext;

        void applyStateSet(ResolvedState& state, const osg::StateSet& stateSet);
        static MaterialBinding getMaterialBinding(const ResolvedState& state, ShaderKind kind);
        // Either makes the draw's fragment shader discard.
        static bool usesAlphaTest(const ResolvedState& state);
        static bool usesClipPlanes(const ResolvedState& state, ShaderKind kind);
        const ResolvedState& resolve(const osgUtil::StateGraph& graph);
        ShaderKind getShaderKind(const osg::Program* program);
        // Sets the values ResolvedState derives from its slots.
        void finishState(ResolvedState& state);
        UniformKey getUniformKey(const std::string& name);
        static Slot<osg::Uniform>* getUniformSlot(ResolvedState& state, UniformKey key);
        id<MTLFunction> getVertexFunction(const PipelineKey& key);
        id<MTLFunction> getFragmentFunction(const PipelineKey& key);
        id<MTLRenderPipelineState> getPipeline(const PipelineKey& key);
        const LightClusters& getLightClusters(const SceneUtil::ViewPointLights& lights,
            const osg::RefMatrix& projection, bool flipY, FrameAllocator& allocator);
        id<MTLDepthStencilState> getDepthState(unsigned function, bool write);

        /// Finds the drawables the renderer runs itself: terrain composite maps and ripple simulations.
        void collectSpecialDrawables(const osgUtil::RenderStage& stage);
        void collectSpecialDrawables(const osgUtil::RenderBin& bin);
        /// The eye-space plane of the stage's first osg::ClipNode plane, if any.
        static std::optional<osg::Vec4f> getStageClipPlane(const osgUtil::RenderStage& stage);
        id<MTLRenderPipelineState> getRipplePipeline(const char* fragmentFunction);
        /// Sets the uniforms and textures of a shader water draw.
        void bindWater(const ResolvedState& state, const osg::Matrixd& modelView, const osg::Matrixd& projection,
            DrawContext& context);
        void renderCompositeMap(Terrain::CompositeMap& compositeMap, id<MTLCommandBuffer> commandBuffer,
            FrameAllocator& allocator, TextureCache& textures);

        void renderStageToTexture(const osgUtil::RenderStage& stage, id<MTLCommandBuffer> commandBuffer,
            FrameAllocator& allocator, TextureCache& textures);
        id<MTLTexture> getRenderTargetDepth(unsigned width, unsigned height);

        void drawBin(const osgUtil::RenderBin& bin, DrawContext& context);
        void drawBinLeaves(const osgUtil::RenderBin& bin, DrawContext& context);
        bool drawWaterSortedLeaves(const std::vector<const osgUtil::RenderLeaf*>& leaves, DrawContext& context);
        void drawLeaf(const osgUtil::RenderLeaf& leaf, DrawContext& context);
        void drawGeometry(const osg::Geometry& geometry, const ResolvedState& state, const osg::Matrixd& modelView,
            const osg::Matrixd& projection, DrawContext& context);
        void drawParticles(const osgParticle::ParticleSystem& particles, const ResolvedState& state,
            const osg::Matrixd& modelView, const osg::Matrixd& projection, DrawContext& context);

        // The texture cache owns the textures for the frame.
        using ShadowMaps = std::array<__unsafe_unretained id<MTLTexture>, sMaxShadowMaps>;
        /// Finds the sun shadow maps a draw receives, in order, stopping at the first one that is missing or disabled.
        /// Returns how many there are.
        static int getShadowMaps(const ResolvedState& state, DrawContext& context, ShadowMaps& shadowMaps);
        void bindShadows(const ResolvedState& state, const ShadowMaps& shadowMaps, int count, DrawContext& context);
        /// Renders a camera that only has a depth attachment, such as a shadow map.
        void renderDepthStage(const osgUtil::RenderStage& stage, const osg::Texture& texture,
            id<MTLCommandBuffer> commandBuffer, FrameAllocator& allocator, TextureCache& textures);

        /// Binds the material maps' textures and their MapUniforms and MaterialUniforms.
        void bindMaterialMaps(const ResolvedState& state, const MaterialBinding& binding,
            const std::array<int, sNumMapSlots>& mapChannels, DrawContext& context);

        /// Sets the pipeline, depth, culling, uniforms and textures for a draw. Returns false if nothing would be
        /// drawn. The vertex attributes of pipelineKey must already be filled in.
        bool prepareDraw(const ResolvedState& state, const MaterialBinding& binding,
            const std::array<int, sNumMapSlots>& mapChannels, PipelineKey& pipelineKey, bool hasVertexColors,
            const osg::Matrixd& modelView, const osg::Matrixd& projection, DrawContext& context);

        id<MTLDevice> mDevice;
        MTLPixelFormat mColorFormat;
        MTLPixelFormat mDepthFormat;
        id<MTLLibrary> mLibrary;
        std::map<std::tuple<int, bool, std::uint32_t, int, bool, bool>, id<MTLFunction>> mVertexFunctions;
        std::map<std::tuple<bool, bool, int, bool, bool, std::uint32_t, int, int, bool>, id<MTLFunction>>
            mFragmentFunctions;
        id<MTLBuffer> mDefaultAttributes;
        id<MTLTexture> mRenderTargetDepth;

        osg::ref_ptr<osgUtil::CullVisitor> mCullVisitor;
        osg::ref_ptr<osgUtil::StateGraph> mStateGraph;
        osg::ref_ptr<osgUtil::RenderStage> mRenderStage;
        osg::RenderInfo mRenderInfo;

        FrameParameters mFrame;
        std::unique_ptr<GeometryCache> mGeometry;
        std::vector<osg::observer_ptr<const Terrain::CompositeMapRenderer>> mCompositeMapRenderers;
        std::vector<std::pair<osg::observer_ptr<const osg::Drawable>, const SceneUtil::RippleSimulation*>>
            mRippleSimulations;
        std::map<std::string, id<MTLRenderPipelineState>> mRipplePipelines;
        osg::observer_ptr<const osg::Drawable> mCanvasDrawable;
        const Fx::Canvas* mCanvas = nullptr;
        // Bound in place of the opaque depth copy where shader water has none
        id<MTLTexture> mFallbackDepth;
        unsigned mFrameNumber = 0;
        std::optional<NSUInteger> mWaterVisibilityOffset;
        bool mWaterDrawn = false;
        double mSimulationTime = 0;
        std::unordered_map<const osgUtil::StateGraph*, ResolvedState> mResolvedStates;
        // Rebuilt every frame
        std::map<std::tuple<const SceneUtil::ViewPointLights*, const osg::RefMatrix*, bool>, LightClusters>
            mLightClusters;
        std::unordered_map<const osg::Program*, ShaderKind> mShaderKinds;
        std::unordered_map<std::string, UniformKey> mUniformKeys;
        std::map<PipelineKey, id<MTLRenderPipelineState>> mPipelines;
        PipelineKey mLastPipelineKey;
        id<MTLRenderPipelineState> mLastPipeline = nil;
        std::map<std::pair<unsigned, bool>, id<MTLDepthStencilState>> mDepthStates;
    };
}

#endif
