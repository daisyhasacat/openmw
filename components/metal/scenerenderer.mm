#include "scenerenderer.hpp"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <limits>
#include <stdexcept>
#include <string_view>
#include <vector>

#include <osg/AlphaFunc>
#include <osg/BlendFunc>
#include <osg/ClipPlane>
#include <osg/ColorMask>
#include <osg/CullFace>
#include <osg/Depth>
#include <osg/FrontFace>
#include <osg/Geometry>
#include <osg/Point>
#include <osg/PolygonOffset>
#include <osg/Program>
#include <osg/Texture2D>

#include <osgParticle/ParticleSystem>

#include <osgUtil/CullVisitor>
#include <osgUtil/PositionalStateContainer>
#include <osgUtil/RenderStage>
#include <osgUtil/StateGraph>

#include <osgViewer/Viewer>

#include <components/fx/canvas.hpp>
#include <components/sceneutil/clusteredlighting.hpp>
#include <components/sceneutil/material.hpp>
#include <components/sceneutil/riggeometry.hpp>
#include <components/sceneutil/ripplesimulation.hpp>
#include <components/sceneutil/texturetype.hpp>
#include <components/sceneutil/util.hpp>
#include <components/settings/values.hpp>
#include <components/terrain/compositemaprenderer.hpp>

#include <shaderinterface.h>

#include "blendfactor.hpp"
#include "depth.hpp"
#include "frameallocator.hpp"
#include "geometrycache.hpp"
#include "lightclusters.hpp"
#include "readback.hpp"
#include "sceneenvironment.hpp"
#include "shaderlibrary.hpp"
#include "texturecache.hpp"

namespace Metal
{
    namespace
    {
        // Attribute numbers in WorldVertexIn in world.metal: position, normal, color, four texture coordinate channels,
        // the tangent, and the bone indices and weights. Attributes with an invalid format in a PipelineKey are left out of the pipeline.
        constexpr std::size_t sPositionAttribute = 0;
        constexpr std::size_t sNormalAttribute = 1;
        constexpr std::size_t sColorAttribute = 2;
        constexpr std::size_t sTexCoordAttribute = 3;
        constexpr std::size_t sTexCoord1Attribute = 4;
        // GPU skinning: up to four palette indices and their weights
        constexpr std::size_t sBoneIndicesAttribute = 8;
        constexpr std::size_t sBoneWeightsAttribute = 9;
        constexpr std::size_t sNumAttributes = 10;
        constexpr int sMaxUVChannels = 4;
        // osgUtil::TangentSpaceGenerator's output, which the ShaderVisitor stores as texture coordinate set 7
        constexpr unsigned sTangentTexCoordSet = 7;

        // Vertex attribute i is read from buffer index sFirstVertexBuffer - i, clear of the shaders' uniform buffer.
        constexpr NSUInteger sFirstVertexBuffer = 30;

        // Offsets of the values used for missing attributes in mDefaultAttributes.
        constexpr NSUInteger sDefaultNormalOffset = 0;
        constexpr NSUInteger sDefaultColorOffset = 16;
        constexpr NSUInteger sDefaultTexCoordOffset = 32;
        constexpr NSUInteger sDefaultTangentOffset = 48;

        constexpr MTLPixelFormat sRenderTargetFormat = MTLPixelFormatRGBA8Unorm;
        constexpr MTLPixelFormat sRenderTargetDepthFormat = MTLPixelFormatDepth32Float;

        // Render targets keep OpenGL's row order, bottom row first, so that texture coordinates mean the same thing
        // whichever API rendered them. Metal's render targets run top-down, hence a Y flip of clip space.
        const osg::Matrixd sRenderTargetFlip = osg::Matrixd::scale(1.0, -1.0, 1.0);

        // MWRender::RenderBin_FirstPerson, whose "DepthClear" bin OpenGL draws after clearing depth.
        constexpr int sFirstPersonBin = 12;
        constexpr double sFirstPersonDepthSlice = METAL_FIRST_PERSON_DEPTH_SLICE;

        // Must match ::DrawUniforms in files/shaders/metal/shaderinterface.h, which uses simd types.
        struct DrawUniforms
        {
            osg::Matrixf mModelViewProjection;
            osg::Matrixf mModelView;
            osg::Matrixf mDiffuseTexMatrix;
            osg::Matrixf mBlendMapTexMatrix;
            osg::Vec4f mMaterialDiffuse;
            osg::Vec4f mMaterialAmbient;
            osg::Vec4f mMaterialEmission;
            osg::Vec4f mMaterialParams;
            osg::Vec4f mMaterialSpecular;
            osg::Vec4f mSunDirection;
            osg::Vec4f mSunDiffuse;
            osg::Vec4f mSunAmbient;
            osg::Vec4f mSunSpecular;
            osg::Vec4f mFogColor;
            osg::Vec4f mFogRange;
            osg::Vec4f mAlphaTest;
            osg::Vec4f mSkyColor;
            osg::Vec4f mSkyParams;
            osg::Vec4f mMoonBlend;
            osg::Vec4f mAtmosphereFade;
            osg::Vec4f mPortalExitPlane;
            osg::Vec4f mPortalBodyPlane;
            osg::Vec4f mWaterClipPlane;
            std::int32_t mFlags[4];
            std::int32_t mFlags2[4];
        };
        static_assert(sizeof(osg::Matrixf) == 64);
        static_assert(sizeof(DrawUniforms) == sizeof(::DrawUniforms));
        static_assert(offsetof(DrawUniforms, mFogRange) == offsetof(::DrawUniforms, fogRange));
        static_assert(offsetof(DrawUniforms, mPortalBodyPlane) == offsetof(::DrawUniforms, portalBodyPlane));
        static_assert(offsetof(DrawUniforms, mFlags2) == offsetof(::DrawUniforms, flags2));
        static_assert(offsetof(DrawUniforms, mMaterialSpecular) == offsetof(::DrawUniforms, materialSpecular));
        static_assert(offsetof(DrawUniforms, mSunSpecular) == offsetof(::DrawUniforms, sunSpecular));

        // Must match ::MapUniforms and ::MaterialUniforms.
        struct MapUniforms
        {
            osg::Vec4f mTransforms[MetalNumMapSlots * 2];
        };
        static_assert(sizeof(MapUniforms) == sizeof(::MapUniforms));

        struct MaterialUniforms
        {
            osg::Vec4f mEnvMapColor;
            osg::Vec4f mBumpMapMatrix;
            osg::Vec4f mEnvMapLumaBias;
        };
        static_assert(sizeof(MaterialUniforms) == sizeof(::MaterialUniforms));

        // Interleaved vertex for particle quads built on the CPU.
        struct ParticleVertex
        {
            float mPosition[3];
            float mColor[4];
            float mTexCoord[2];
        };
        static_assert(sizeof(ParticleVertex) == 36);

        // From files/shaders/lib/sky/passes.glsl
        constexpr int sSunflashQueryPass = 5;

        // SceneUtil::disableFog sets the fog distances to 10000000.
        constexpr float sDisabledFogDistance = 1000000.f;

        static_assert(sizeof(SceneUtil::PointLight) == sizeof(MetalPointLight));
        static_assert(offsetof(SceneUtil::PointLight, mAmbient) == offsetof(MetalPointLight, ambient));
        static_assert(offsetof(SceneUtil::PointLight, mRadius) == offsetof(MetalPointLight, radius));

        MTLVertexFormat toVertexFormat(const osg::Array& array)
        {
            const GLenum type = array.getDataType();
            const unsigned size = array.getDataSize();
            if (type == GL_FLOAT)
            {
                switch (size)
                {
                    case 1:
                        return MTLVertexFormatFloat;
                    case 2:
                        return MTLVertexFormatFloat2;
                    case 3:
                        return MTLVertexFormatFloat3;
                    case 4:
                        return MTLVertexFormatFloat4;
                }
            }
            else if (type == GL_UNSIGNED_SHORT && size == 4)
                return MTLVertexFormatUShort4;
            else if (type == GL_UNSIGNED_BYTE)
            {
                switch (size)
                {
                    case 2:
                        return MTLVertexFormatUChar2Normalized;
                    case 3:
                        return MTLVertexFormatUChar3Normalized;
                    case 4:
                        return MTLVertexFormatUChar4Normalized;
                }
            }
            return MTLVertexFormatInvalid;
        }

        // OSG state keeps conventional depth ordering; scene passes use reversed depth on the GPU.
        MTLCompareFunction toCompareFunction(unsigned function)
        {
            switch (function)
            {
                case GL_NEVER:
                    return MTLCompareFunctionNever;
                case GL_LESS:
                    return MTLCompareFunctionGreater;
                case GL_EQUAL:
                    return MTLCompareFunctionEqual;
                case GL_LEQUAL:
                    return MTLCompareFunctionGreaterEqual;
                case GL_GREATER:
                    return MTLCompareFunctionLess;
                case GL_NOTEQUAL:
                    return MTLCompareFunctionNotEqual;
                case GL_GEQUAL:
                    return MTLCompareFunctionLessEqual;
                default:
                    return MTLCompareFunctionAlways;
            }
        }

        bool usesMipmaps(osg::Texture::FilterMode filter)
        {
            return filter != osg::Texture::LINEAR && filter != osg::Texture::NEAREST;
        }

        template <class T, class Slot>
        void applyAttribute(Slot& slot, const osg::Object* attribute, unsigned value)
        {
            if (slot.mValue != nullptr && (slot.mOverride & osg::StateAttribute::OVERRIDE)
                && !(value & osg::StateAttribute::PROTECTED))
                return;
            slot.mValue = static_cast<const T*>(attribute);
            slot.mOverride = value;
        }

        // The index of a uniform named prefix followed by one digit below count
        std::optional<std::size_t> getUniformIndex(std::string_view name, std::string_view prefix, std::size_t count)
        {
            if (name.size() != prefix.size() + 1 || !name.starts_with(prefix) || name.back() < '0')
                return std::nullopt;
            const auto index = static_cast<std::size_t>(name.back() - '0');
            if (index >= count)
                return std::nullopt;
            return index;
        }

        template <class Slot>
        void applyMode(Slot& slot, unsigned value)
        {
            if ((slot.mOverride & osg::StateAttribute::OVERRIDE) && !(value & osg::StateAttribute::PROTECTED))
                return;
            slot.mEnabled = (value & osg::StateAttribute::ON) != 0;
            slot.mOverride = value;
        }
    }

    struct SceneRenderer::DrawContext
    {
        id<MTLRenderCommandEncoder> mEncoder;
        FrameAllocator& mAllocator;
        TextureCache& mTextures;
        MTLPixelFormat mColorFormat;
        MTLPixelFormat mDepthFormat;
        MTLPixelFormat mNormalsFormat = MTLPixelFormatInvalid;
        id<MTLRenderPipelineState> mBoundPipeline = nil;
        id<MTLDepthStencilState> mBoundDepthState = nil;
        MTLCullMode mBoundCullMode = MTLCullModeNone;
        unsigned mDrawCalls = 0;
        // The visibility result offset that water draws count their passing samples at, if any
        std::optional<NSUInteger> mWaterVisibilityOffset = std::nullopt;
        bool mWaterDrawn = false;
        // Set when drawing into a render target; see sRenderTargetFlip.
        bool mFlipY = false;
        // The current leaf's projection, before any flip, for the light clusters
        const osg::RefMatrix* mProjection = nullptr;
        // The pass's front face winding; osg::FrontFace CLOCKWISE reverses it for a draw.
        MTLWinding mWinding = MTLWindingCounterClockwise;
        MTLWinding mBoundWinding = MTLWindingCounterClockwise;
        // osg::PolygonOffset as depth bias, and GL_DEPTH_CLAMP
        osg::Vec2f mBoundDepthBias = osg::Vec2f();
        MTLDepthClipMode mBoundDepthClipMode = MTLDepthClipModeClip;
        // The main pass's viewport, which the first-person bin narrows to its own depth slice
        std::optional<MTLViewport> mViewport = std::nullopt;
        // The stage's osg::ClipNode plane, in eye space
        std::optional<osg::Vec4f> mClipPlane = std::nullopt;
        osg::Vec4f mWaterClipPlane{};
        // Splits the pass to copy the scene before the water surface, once.
        const OpaqueCapture* mCaptureOpaque = nullptr;
        bool mOpaqueCaptured = false;
        id<MTLTexture> mOpaqueColor = nil;
        id<MTLTexture> mOpaqueDepth = nil;

        // What is bound to the encoder, to skip redundant bindings, which cost the driver resource tracking per call.
        static constexpr std::size_t sNumBindings = 32;
        std::array<__unsafe_unretained id<MTLBuffer>, sNumBindings> mVertexBuffers{};
        std::array<NSUInteger, sNumBindings> mVertexOffsets{};
        std::array<__unsafe_unretained id<MTLBuffer>, sNumBindings> mFragmentBuffers{};
        std::array<NSUInteger, sNumBindings> mFragmentOffsets{};
        std::array<__unsafe_unretained id<MTLTexture>, sNumBindings> mFragmentTextures{};
        std::array<__unsafe_unretained id<MTLSamplerState>, sNumBindings> mFragmentSamplers{};

        void beginEncoder(id<MTLRenderCommandEncoder> encoder, MTLWinding winding)
        {
            mEncoder = encoder;
            mVertexBuffers.fill(nil);
            mFragmentBuffers.fill(nil);
            mFragmentTextures.fill(nil);
            mFragmentSamplers.fill(nil);
            mBoundPipeline = nil;
            mBoundDepthState = nil;
            mWinding = mBoundWinding = winding;
            mBoundCullMode = MTLCullModeNone;
            mBoundDepthBias = osg::Vec2f();
            mBoundDepthClipMode = MTLDepthClipModeClip;
            [mEncoder setFrontFacingWinding:winding];
            [mEncoder setCullMode:MTLCullModeNone];
            [mEncoder setDepthBias:0 slopeScale:0 clamp:0];
            [mEncoder setDepthClipMode:MTLDepthClipModeClip];
        }

        // The bound objects are only compared by identity. The command buffer retains whatever is bound to it, so an
        // object recorded here outlives the encoder and its address cannot be reused for another object meanwhile.
        void setVertexBuffer(id<MTLBuffer> buffer, NSUInteger offset, NSUInteger index)
        {
            if (index >= sNumBindings)
                return [mEncoder setVertexBuffer:buffer offset:offset atIndex:index];
            if (mVertexBuffers[index] == buffer)
            {
                if (mVertexOffsets[index] != offset)
                    [mEncoder setVertexBufferOffset:offset atIndex:index];
            }
            else
                [mEncoder setVertexBuffer:buffer offset:offset atIndex:index];
            mVertexBuffers[index] = buffer;
            mVertexOffsets[index] = offset;
        }

        void setFragmentBuffer(id<MTLBuffer> buffer, NSUInteger offset, NSUInteger index)
        {
            if (index >= sNumBindings)
                return [mEncoder setFragmentBuffer:buffer offset:offset atIndex:index];
            if (mFragmentBuffers[index] == buffer)
            {
                if (mFragmentOffsets[index] != offset)
                    [mEncoder setFragmentBufferOffset:offset atIndex:index];
            }
            else
                [mEncoder setFragmentBuffer:buffer offset:offset atIndex:index];
            mFragmentBuffers[index] = buffer;
            mFragmentOffsets[index] = offset;
        }

        void setVertexBytes(const void* bytes, NSUInteger length, NSUInteger index)
        {
            [mEncoder setVertexBytes:bytes length:length atIndex:index];
            if (index < sNumBindings)
                mVertexBuffers[index] = nil;
        }

        void setFragmentBytes(const void* bytes, NSUInteger length, NSUInteger index)
        {
            [mEncoder setFragmentBytes:bytes length:length atIndex:index];
            if (index < sNumBindings)
                mFragmentBuffers[index] = nil;
        }

        // Copies a draw's uniforms once, for both stages at buffer 0.
        void setUniforms(const void* bytes, std::size_t length)
        {
            const FrameAllocator::Allocation allocation = mAllocator.allocate(length);
            std::memcpy(allocation.mData, bytes, length);
            setVertexBuffer(allocation.mBuffer, allocation.mOffset, 0);
            setFragmentBuffer(allocation.mBuffer, allocation.mOffset, 0);
        }

        void setFragmentTexture(id<MTLTexture> texture, NSUInteger index)
        {
            if (index < sNumBindings)
            {
                if (mFragmentTextures[index] == texture)
                    return;
                mFragmentTextures[index] = texture;
            }
            [mEncoder setFragmentTexture:texture atIndex:index];
        }

        void setFragmentSamplerState(id<MTLSamplerState> sampler, NSUInteger index)
        {
            if (index < sNumBindings)
            {
                if (mFragmentSamplers[index] == sampler)
                    return;
                mFragmentSamplers[index] = sampler;
            }
            [mEncoder setFragmentSamplerState:sampler atIndex:index];
        }

        void drawPrimitives(MTLPrimitiveType type, NSUInteger start, NSUInteger count)
        {
            ++mDrawCalls;
            [mEncoder drawPrimitives:type vertexStart:start vertexCount:count];
        }

        void drawIndexedPrimitives(
            MTLPrimitiveType type, NSUInteger count, MTLIndexType indexType, const BufferRange& indices)
        {
            ++mDrawCalls;
            [mEncoder drawIndexedPrimitives:type
                                 indexCount:count
                                  indexType:indexType
                                indexBuffer:indices.mBuffer
                          indexBufferOffset:indices.mOffset];
        }
    };

    SceneRenderer::SceneRenderer(
        id<MTLDevice> device, MTLPixelFormat colorFormat, MTLPixelFormat depthFormat, id<MTLLibrary> library)
        : mDevice(device)
        , mColorFormat(colorFormat)
        , mDepthFormat(depthFormat)
        , mLibrary(library)
        , mCullVisitor(new osgUtil::CullVisitor)
        , mStateGraph(new osgUtil::StateGraph)
        , mRenderStage(new osgUtil::RenderStage)
        , mGeometry(std::make_unique<GeometryCache>(device))
    {
        // Skinned meshes keep their vertices in static buffers, and the vertex functions blend the bones.
        SceneUtil::RigGeometry::setGpuSkinning(true);

        // Normal, color, texture coordinates and tangent, at the sDefault*Offset offsets
        const float defaults[16] = { 0.f, 0.f, 1.f, 0.f, 1.f, 1.f, 1.f, 1.f, 0.f, 0.f, 0.f, 0.f, 1.f, 0.f, 0.f, 1.f };
        mDefaultAttributes = [mDevice newBufferWithBytes:defaults
                                                  length:sizeof(defaults)
                                                 options:MTLResourceStorageModeShared];

        MTLTextureDescriptor* depthDescriptor =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                               width:1
                                                              height:1
                                                           mipmapped:NO];
        depthDescriptor.usage = MTLTextureUsageShaderRead;
        depthDescriptor.storageMode = MTLStorageModePrivate;
        mFallbackDepth = [mDevice newTextureWithDescriptor:depthDescriptor];
    }

    SceneRenderer::~SceneRenderer() = default;

    void SceneRenderer::cull(osgViewer::Viewer& viewer)
    {
        osg::Camera* camera = viewer.getCamera();
        const osg::FrameStamp* frameStamp = viewer.getFrameStamp();

        // Mirrors osgUtil::SceneView::cullStage for the main camera.
        mCullVisitor->reset();
        mCullVisitor->setFrameStamp(const_cast<osg::FrameStamp*>(frameStamp));
        mCullVisitor->setTraversalNumber(frameStamp->getFrameNumber());
        mCullVisitor->inheritCullSettings(*camera);
        mCullVisitor->setTraversalMask(camera->getCullMask());
        mCullVisitor->setStateGraph(mStateGraph);
        mCullVisitor->setRenderStage(mRenderStage);

        mRenderInfo.setState(camera->getGraphicsContext() ? camera->getGraphicsContext()->getState() : nullptr);
        mRenderInfo.setView(&viewer);
        mCullVisitor->setRenderInfo(mRenderInfo);

        mRenderStage->reset();
        mStateGraph->clean();

        osg::ref_ptr<osg::RefMatrix> projection = new osg::RefMatrix(camera->getProjectionMatrix());
        osg::ref_ptr<osg::RefMatrix> modelView = new osg::RefMatrix(camera->getViewMatrix());

        mRenderStage->setCamera(camera);
        mRenderStage->setViewport(camera->getViewport());
        mRenderStage->setInitialViewMatrix(modelView);

        if (camera->getStateSet() != nullptr)
            mCullVisitor->pushStateSet(camera->getStateSet());
        mCullVisitor->pushViewport(camera->getViewport());
        mCullVisitor->pushProjectionMatrix(projection);
        mCullVisitor->pushModelViewMatrix(modelView, osg::Transform::ABSOLUTE_RF);

        if (osg::Callback* callback = camera->getCullCallback())
            callback->run(camera, mCullVisitor);
        else
            mCullVisitor->traverse(*camera);

        mCullVisitor->popModelViewMatrix();
        mCullVisitor->popProjectionMatrix();
        mCullVisitor->popViewport();
        if (camera->getStateSet() != nullptr)
            mCullVisitor->popStateSet();

        mRenderStage->sort();
        mStateGraph->prune();

        mCompositeMapRenderers.clear();
        mRippleSimulations.clear();
        mCanvasDrawable = nullptr;
        mCanvas = nullptr;
        collectSpecialDrawables(*mRenderStage);
    }

    const Fx::Canvas* SceneRenderer::getPostProcessingCanvas() const
    {
        osg::ref_ptr<const osg::Drawable> drawable;
        return mCanvasDrawable.lock(drawable) ? mCanvas : nullptr;
    }

    void SceneRenderer::beginFrame(unsigned frameNumber, double simulationTime, const SceneEnvironment& environment,
        const osg::Matrixd& viewMatrix)
    {
        mFrameNumber = frameNumber;
        mSimulationTime = simulationTime;
        mGeometry->beginFrame(frameNumber);
        mResolvedStates.clear();
        mLightClusters.clear();

        osg::Vec3f sunDirection(
            environment.mSunPosition.x(), environment.mSunPosition.y(), environment.mSunPosition.z());
        sunDirection = osg::Matrixd::transform3x3(sunDirection, viewMatrix);
        sunDirection.normalize();
        mFrame.mSunDirection = osg::Vec4f(sunDirection, 0.f);
        mFrame.mSunDiffuse = environment.mSunDiffuse;
        mFrame.mSunAmbient = environment.mSunAmbient;
        mFrame.mFogColor = environment.mFogColor;
        mFrame.mFogRange = osg::Vec4f(environment.mFogStart, environment.mFogEnd, 0.f, 0.f);
    }

    unsigned SceneRenderer::draw(__strong id<MTLRenderCommandEncoder>& encoder, FrameAllocator& allocator,
        TextureCache& textures, const OpaqueCapture& captureOpaque, MTLPixelFormat normalsFormat,
        const MTLViewport* viewport)
    {
        DrawContext context{ encoder, allocator, textures, mColorFormat, mDepthFormat };
        context.mNormalsFormat = normalsFormat;
        if (viewport != nullptr)
            context.mViewport = *viewport;
        context.beginEncoder(encoder, MTLWindingCounterClockwise);
        context.mClipPlane = getStageClipPlane(*mRenderStage);
        context.mWaterVisibilityOffset = mWaterVisibilityOffset;
        if (captureOpaque)
            context.mCaptureOpaque = &captureOpaque;

        [context.mEncoder pushDebugGroup:@"Scene"];
        drawBin(*mRenderStage, context);
        [context.mEncoder popDebugGroup];
        encoder = context.mEncoder;
        mWaterDrawn = context.mWaterDrawn;

        mGeometry->collectGarbage();

        return context.mDrawCalls;
    }

    void SceneRenderer::collectSpecialDrawables(const osgUtil::RenderStage& stage)
    {
        // Terrain's compile camera and the ripple camera are PRE_RENDER stages without a color attachment. Their
        // drawables must still be collected: renderStageToTexture deliberately skips cameras without an attachment.
        for (const auto& [order, child] : stage.getPreRenderList())
            collectSpecialDrawables(*child);
        collectSpecialDrawables(static_cast<const osgUtil::RenderBin&>(stage));
        for (const auto& [order, child] : stage.getPostRenderList())
            collectSpecialDrawables(*child);
    }

    void SceneRenderer::collectSpecialDrawables(const osgUtil::RenderBin& bin)
    {
        const auto collect = [this](const osgUtil::RenderLeaf& leaf) {
            const osg::Drawable* drawable = leaf.getDrawable();
            if (const auto* renderer = dynamic_cast<const Terrain::CompositeMapRenderer*>(drawable))
            {
                for (const auto& known : mCompositeMapRenderers)
                    if (known.get() == renderer)
                        return;
                mCompositeMapRenderers.emplace_back(renderer);
            }
            else if (const auto* canvas = dynamic_cast<const Fx::Canvas*>(drawable))
            {
                mCanvasDrawable = drawable;
                mCanvas = canvas;
            }
            else if (const auto* simulation = dynamic_cast<const SceneUtil::RippleSimulation*>(drawable))
            {
                for (const auto& [known, knownSimulation] : mRippleSimulations)
                    if (knownSimulation == simulation)
                        return;
                mRippleSimulations.emplace_back(drawable, simulation);
            }
        };

        for (const auto& [number, child] : bin.getRenderBinList())
            collectSpecialDrawables(*child);
        for (const osgUtil::RenderLeaf* leaf : bin.getRenderLeafList())
            collect(*leaf);
        for (const osgUtil::StateGraph* graph : bin.getStateGraphList())
            for (const osg::ref_ptr<osgUtil::RenderLeaf>& leaf : graph->_leaves)
                collect(*leaf);
    }

    id<MTLRenderPipelineState> SceneRenderer::getRipplePipeline(const char* fragmentFunction)
    {
        const auto found = mRipplePipelines.find(fragmentFunction);
        if (found != mRipplePipelines.end())
            return found->second;

        MTLRenderPipelineDescriptor* descriptor = [MTLRenderPipelineDescriptor new];
        descriptor.label = @"Water ripples";
        descriptor.vertexFunction = getShaderFunction(mLibrary, "rippleVertex");
        descriptor.fragmentFunction = getShaderFunction(mLibrary, fragmentFunction);
        descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;

        NSError* error = nil;
        id<MTLRenderPipelineState> pipeline = [mDevice newRenderPipelineStateWithDescriptor:descriptor error:&error];
        if (pipeline == nil)
            throw std::runtime_error(
                std::string("Failed to create ripple pipeline: ") + error.localizedDescription.UTF8String);
        mRipplePipelines.emplace(fragmentFunction, pipeline);
        return pipeline;
    }

    void SceneRenderer::renderRipples(
        id<MTLCommandBuffer> commandBuffer, FrameAllocator& /*allocator*/, TextureCache& textures)
    {
        constexpr unsigned size = SceneUtil::RippleSimulation::sTextureSize;
        for (const auto& [observer, simulation] : mRippleSimulations)
        {
            osg::ref_ptr<const osg::Drawable> drawable;
            if (!observer.lock(drawable))
                continue;
            const SceneUtil::RippleSimulation::Frame& frame = simulation->getFrame(mFrameNumber);
            if (frame.mPaused)
                continue;

            bool created[2] = { false, false };
            const id<MTLTexture> targets[2] = {
                textures.getRenderTarget(*simulation->getTexture(0), size, size, false, &created[0],
                    MTLPixelFormatRGBA16Float),
                textures.getRenderTarget(*simulation->getTexture(1), size, size, false, &created[1],
                    MTLPixelFormatRGBA16Float),
            };

            RippleUniforms uniforms{};
            const std::size_t count = std::min<std::size_t>(frame.mPositions.size(), std::size(uniforms.positions));
            uniforms.params = simd_make_float4(frame.mOffset.x(), frame.mOffset.y(),
                static_cast<float>(frame.mSimulationTime), static_cast<float>(count));
            for (std::size_t i = 0; i < count; ++i)
                uniforms.positions[i]
                    = simd_make_float4(frame.mPositions[i].x(), frame.mPositions[i].y(), frame.mPositions[i].z(), 0.f);

            // Stamp the ripples from texture 0 into texture 1, then step the waves from texture 1 back into texture
            // 0. A new texture 0 starts flat.
            const auto pass = [&](id<MTLTexture> target, id<MTLTexture> source, const char* function, bool clearSource) {
                if (clearSource)
                {
                    MTLRenderPassDescriptor* clear = [MTLRenderPassDescriptor renderPassDescriptor];
                    clear.colorAttachments[0].texture = source;
                    clear.colorAttachments[0].loadAction = MTLLoadActionClear;
                    clear.colorAttachments[0].storeAction = MTLStoreActionStore;
                    clear.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
                    [[commandBuffer renderCommandEncoderWithDescriptor:clear] endEncoding];
                }
                MTLRenderPassDescriptor* descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
                descriptor.colorAttachments[0].texture = target;
                descriptor.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                descriptor.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:descriptor];
                encoder.label = @"Water ripples";
                [encoder setRenderPipelineState:getRipplePipeline(function)];
                [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];
                [encoder setFragmentTexture:source atIndex:0];
                [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [encoder endEncoding];
            };
            pass(targets[1], targets[0], "rippleBlobber", created[0]);
            pass(targets[0], targets[1], "rippleSimulate", false);
        }
    }

    std::optional<osg::Vec4f> SceneRenderer::getStageClipPlane(const osgUtil::RenderStage& stage)
    {
        // The CullVisitor registers a ClipNode's planes with the stage, with the model view matrix at the node.
        const osgUtil::PositionalStateContainer* container = stage.getPositionalStateContainer();
        if (container == nullptr)
            return std::nullopt;
        for (const auto& [attribute, matrix] :
            const_cast<osgUtil::PositionalStateContainer*>(container)->getAttrMatrixList())
        {
            const auto* clipPlane = dynamic_cast<const osg::ClipPlane*>(attribute.get());
            if (clipPlane == nullptr)
                continue;
            osg::Plane plane(clipPlane->getClipPlane());
            if (matrix != nullptr)
                plane.transform(*matrix);
            return osg::Vec4f(plane.asVec4());
        }
        return std::nullopt;
    }

    void SceneRenderer::renderCompositeMaps(
        id<MTLCommandBuffer> commandBuffer, FrameAllocator& allocator, TextureCache& textures)
    {
        for (const auto& observer : mCompositeMapRenderers)
        {
            osg::ref_ptr<const Terrain::CompositeMapRenderer> renderer;
            if (!observer.lock(renderer))
                continue;
            renderer->processCompileQueue([&](Terrain::CompositeMap& compositeMap) {
                renderCompositeMap(compositeMap, commandBuffer, allocator, textures);
            });
        }
    }

    void SceneRenderer::renderCompositeMap(Terrain::CompositeMap& compositeMap, id<MTLCommandBuffer> commandBuffer,
        FrameAllocator& allocator, TextureCache& textures)
    {
        // As in CompositeMapRenderer::compile: with no other references, the texture is no longer needed.
        if (compositeMap.mTexture->referenceCount() <= 1)
        {
            compositeMap.mCompiled = compositeMap.mDrawables.size();
            return;
        }

        const osg::Texture2D& texture = *compositeMap.mTexture;
        const unsigned width = static_cast<unsigned>(std::max(texture.getTextureWidth(), 1));
        const unsigned height = static_cast<unsigned>(std::max(texture.getTextureHeight(), 1));
        const bool mipmapped = usesMipmaps(texture.getFilter(osg::Texture::MIN_FILTER));
        id<MTLTexture> target = textures.getRenderTarget(texture, width, height, mipmapped);

        MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target;
        pass.colorAttachments[0].loadAction = compositeMap.mCompiled == 0 ? MTLLoadActionClear : MTLLoadActionLoad;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);

        id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:pass];
        encoder.label = @"Terrain composite map";
        [encoder setViewport:MTLViewport{ 0, 0, static_cast<double>(width), static_cast<double>(height), 0, 1 }];

        DrawContext context{ encoder, allocator, textures, sRenderTargetFormat, MTLPixelFormatInvalid };
        // The Y flip mirrors the image, which reverses winding.
        context.beginEncoder(encoder, MTLWindingClockwise);

        // The passes are quads already in clip space.
        const osg::Matrixd modelView;
        const osg::Matrixd& projection = sRenderTargetFlip;

        for (std::size_t i = compositeMap.mCompiled; i < compositeMap.mDrawables.size(); ++i)
        {
            const osg::Drawable* drawable = compositeMap.mDrawables[i].get();
            if (const osg::Geometry* geometry = drawable != nullptr ? drawable->asGeometry() : nullptr)
            {
                ResolvedState state;
                if (const osg::StateSet* stateSet = geometry->getStateSet())
                    applyStateSet(state, *stateSet);
                finishState(state);
                drawGeometry(*geometry, state, modelView, projection, context);
            }
            compositeMap.mDrawables[i] = nullptr;
            ++compositeMap.mCompiled;
        }
        if (compositeMap.mCompiled == compositeMap.mDrawables.size())
            compositeMap.mDrawables = std::vector<osg::ref_ptr<osg::Drawable>>();

        [encoder endEncoding];

        if (mipmapped)
        {
            id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
            [blit generateMipmapsForTexture:target];
            [blit endEncoding];
        }
    }

    void SceneRenderer::renderPreRenderStages(
        id<MTLCommandBuffer> commandBuffer, FrameAllocator& allocator, TextureCache& textures)
    {
        for (const auto& [order, stage] : mRenderStage->getPreRenderList())
            renderStageToTexture(*stage, commandBuffer, allocator, textures);
    }

    id<MTLTexture> SceneRenderer::getRenderTargetDepth(unsigned width, unsigned height)
    {
        if (mRenderTargetDepth != nil && mRenderTargetDepth.width >= width && mRenderTargetDepth.height >= height)
            return mRenderTargetDepth;

        width = std::max(width, mRenderTargetDepth != nil ? static_cast<unsigned>(mRenderTargetDepth.width) : 0u);
        height = std::max(height, mRenderTargetDepth != nil ? static_cast<unsigned>(mRenderTargetDepth.height) : 0u);
        MTLTextureDescriptor* descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:sRenderTargetDepthFormat
                                                                                              width:width
                                                                                             height:height
                                                                                          mipmapped:NO];
        descriptor.usage = MTLTextureUsageRenderTarget;
        // This scratch depth is cleared and discarded in each reflection/preview pass, never sampled.
        descriptor.storageMode = MTLStorageModeMemoryless;
        mRenderTargetDepth = [mDevice newTextureWithDescriptor:descriptor];
        mRenderTargetDepth.label = @"Render target depth";
        return mRenderTargetDepth;
    }

    void SceneRenderer::renderDepthStage(const osgUtil::RenderStage& stage, const osg::Texture& texture,
        id<MTLCommandBuffer> commandBuffer, FrameAllocator& allocator, TextureCache& textures)
    {
        const osg::Viewport* viewport = stage.getViewport();
        unsigned width = static_cast<unsigned>(std::max(texture.getTextureWidth(), 0));
        unsigned height = static_cast<unsigned>(std::max(texture.getTextureHeight(), 0));
        if ((width == 0 || height == 0) && viewport != nullptr)
        {
            width = static_cast<unsigned>(viewport->x() + viewport->width());
            height = static_cast<unsigned>(viewport->y() + viewport->height());
        }
        if (width == 0 || height == 0)
            return;

        // Receivers sample this as a depth texture, in OpenGL row order like the other render targets.
        id<MTLTexture> target
            = textures.getRenderTarget(texture, width, height, false, nullptr, sRenderTargetDepthFormat);

        MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.depthAttachment.texture = target;
        pass.depthAttachment.loadAction = MTLLoadActionClear;
        pass.depthAttachment.storeAction = MTLStoreActionStore;
        pass.depthAttachment.clearDepth = 1.0 - stage.getClearDepth();

        id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:pass];
        encoder.label = stage.getCamera()->getName().empty()
            ? @"Depth"
            : [NSString stringWithUTF8String:stage.getCamera()->getName().c_str()];
        if (viewport != nullptr)
            [encoder setViewport:MTLViewport{ viewport->x(), viewport->y(), viewport->width(), viewport->height(), 0,
                                     1 }];
        else
            [encoder setViewport:MTLViewport{ 0, 0, static_cast<double>(width), static_cast<double>(height), 0, 1 }];

        DrawContext context{ encoder, allocator, textures, MTLPixelFormatInvalid, sRenderTargetDepthFormat };
        context.mFlipY = true;
        context.beginEncoder(encoder, MTLWindingClockwise);
        context.mClipPlane = getStageClipPlane(stage);
        drawBin(stage, context);

        [encoder endEncoding];
    }

    void SceneRenderer::renderStageToTexture(const osgUtil::RenderStage& stage, id<MTLCommandBuffer> commandBuffer,
        FrameAllocator& allocator, TextureCache& textures)
    {
        // Nested render-to-texture cameras render first, as in osgUtil::RenderStage::drawPreRenderStages.
        for (const auto& [order, nested] : stage.getPreRenderList())
            renderStageToTexture(*nested, commandBuffer, allocator, textures);

        const osg::Camera* camera = stage.getCamera();
        if (camera == nullptr)
            return;

        const osg::Camera::BufferAttachmentMap& attachments = camera->getBufferAttachmentMap();
        auto found = attachments.find(osg::Camera::COLOR_BUFFER);
        if (found == attachments.end())
            found = attachments.find(osg::Camera::COLOR_BUFFER0);
        if (found == attachments.end())
        {
            // Shadow maps render depth only.
            const auto depth = attachments.find(osg::Camera::DEPTH_BUFFER);
            if (depth != attachments.end() && depth->second._texture != nullptr)
                renderDepthStage(stage, *depth->second._texture, commandBuffer, allocator, textures);
            return;
        }

        // A camera can render into a texture, an image, or both, such as GlobalMap's overlay updates with a CPU copy.
        const osg::Camera::Attachment& colorAttachment = found->second;
        const osg::Texture* texture = colorAttachment._texture.get();
        osg::Image* image = colorAttachment._image.get();
        if (texture == nullptr && image == nullptr)
            return;

        const osg::Viewport* viewport = stage.getViewport();
        unsigned width = static_cast<unsigned>(std::max(colorAttachment.width(), 0));
        unsigned height = static_cast<unsigned>(std::max(colorAttachment.height(), 0));
        if ((width == 0 || height == 0) && viewport != nullptr)
        {
            width = static_cast<unsigned>(viewport->x() + viewport->width());
            height = static_cast<unsigned>(viewport->y() + viewport->height());
        }
        if (width == 0 || height == 0)
            return;

        const bool mipmapped = texture != nullptr && usesMipmaps(texture->getFilter(osg::Texture::MIN_FILTER));
        bool created = false;
        id<MTLTexture> target = texture != nullptr
            ? textures.getRenderTarget(*texture, width, height, mipmapped, &created)
            : textures.getRenderTarget(*image, width, height, false, &created);

        const GLbitfield clearMask = stage.getClearMask();
        osg::Vec4 clearColor = stage.getClearColor();
        // The atmosphere mesh fades out at the horizon. Reflections must show the scene's fog behind it,
        // just like the main camera, rather than the RTT camera's default black clear color.
        if (const osg::StateSet* stateSet = camera->getStateSet())
        {
            bool reflection = false;
            if (const osg::Uniform* uniform = stateSet->getUniform("isReflection");
                uniform != nullptr && uniform->get(reflection) && reflection)
                clearColor = mFrame.mFogColor;
        }

        MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        if (clearMask & GL_COLOR_BUFFER_BIT)
        {
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].clearColor
                = MTLClearColorMake(clearColor.r(), clearColor.g(), clearColor.b(), clearColor.a());
        }
        else if (created)
        {
            // A fresh texture has undefined contents; OpenGL's would read as transparent black.
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
        }
        else
            pass.colorAttachments[0].loadAction = MTLLoadActionLoad;

        pass.depthAttachment.texture = getRenderTargetDepth(width, height);
        pass.depthAttachment.loadAction = MTLLoadActionClear;
        pass.depthAttachment.storeAction = MTLStoreActionDontCare;
        pass.depthAttachment.clearDepth = 1.0 - stage.getClearDepth();

        id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:pass];
        encoder.label = camera->getName().empty() ? @"Render to texture"
                                                  : [NSString stringWithUTF8String:camera->getName().c_str()];

        // With rows kept in OpenGL order, an OpenGL viewport's bottom-left origin is the Metal viewport's origin.
        if (viewport != nullptr)
            [encoder setViewport:MTLViewport{ viewport->x(), viewport->y(), viewport->width(), viewport->height(), 0,
                                     1 }];
        else
            [encoder setViewport:MTLViewport{ 0, 0, static_cast<double>(width), static_cast<double>(height), 0, 1 }];

        DrawContext context{ encoder, allocator, textures, sRenderTargetFormat, sRenderTargetDepthFormat };
        context.mFlipY = true;
        context.beginEncoder(encoder, MTLWindingClockwise);
        context.mClipPlane = getStageClipPlane(stage);
        drawBin(stage, context);

        [encoder endEncoding];

        if (mipmapped)
        {
            id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
            [blit generateMipmapsForTexture:target];
            [blit endEncoding];
        }

        if (image != nullptr && image->getDataType() == GL_UNSIGNED_BYTE
            && (image->getPixelFormat() == GL_RGBA || image->getPixelFormat() == GL_RGB))
        {
            // Match OSG's glReadPixels(viewport): GlobalMap copies this image at the viewport's offset into its
            // CPU overlay. Reading the whole attachment here would overrun that destination at nonzero offsets.
            const auto region = getReadbackRegion(width, height, viewport);
            if (!region)
                return;
            const unsigned readbackWidth = region->mWidth;
            const unsigned readbackHeight = region->mHeight;
            const GLenum pixelFormat = image->getPixelFormat();
            image->allocateImage(
                static_cast<int>(readbackWidth), static_cast<int>(readbackHeight), 1, pixelFormat, GL_UNSIGNED_BYTE);

            const NSUInteger bytesPerRow = readbackWidth * 4;
            id<MTLBuffer> readback = [mDevice newBufferWithLength:bytesPerRow * readbackHeight
                                                          options:MTLResourceStorageModeShared];
            id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
            [blit copyFromTexture:target
                             sourceSlice:0
                             sourceLevel:0
                            sourceOrigin:MTLOriginMake(region->mX, region->mY, 0)
                              sourceSize:MTLSizeMake(readbackWidth, readbackHeight, 1)
                                toBuffer:readback
                       destinationOffset:0
                  destinationBytesPerRow:bytesPerRow
                destinationBytesPerImage:bytesPerRow * readbackHeight];
            [blit endEncoding];

            osg::ref_ptr<osg::Image> destination = image;
            [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer>) {
                const auto* source = static_cast<const std::uint8_t*>(readback.contents);
                const unsigned channels = pixelFormat == GL_RGBA ? 4 : 3;
                for (unsigned y = 0; y < readbackHeight; ++y)
                {
                    std::uint8_t* row = destination->data(0, y);
                    for (unsigned x = 0; x < readbackWidth; ++x)
                        std::memcpy(row + x * channels, source + y * bytesPerRow + x * 4, channels);
                }
                destination->dirty();
            }];
        }
    }

    void SceneRenderer::drawBin(const osgUtil::RenderBin& bin, DrawContext& context)
    {
        // The distortion bin writes a post-processing mask with depth testing bypassed.
        // Until Metal has that pass, leave the effect's visible geometry to the regular bins.
        if (const osg::StateSet* stateSet = bin.getStateSet(); stateSet && stateSet->getDefinePair("DISTORTION"))
            return;

        // OpenGL clears depth before the first-person bin (DepthClearCallback), so the world never hides the
        // hands. Metal cannot clear mid-pass: draw the bin into the depth slice nearest the eye instead (reversed
        // depth, so [1 - slice, 1]). It still depth tests against itself, and nothing in the scene reaches it.
        if (bin.getBinNum() == sFirstPersonBin && bin.getDrawCallback() != nullptr && context.mViewport
            && bin.getStage() == mRenderStage.get())
        {
            MTLViewport slice = *context.mViewport;
            slice.znear = 1.0 - sFirstPersonDepthSlice;
            slice.zfar = 1.0;
            [context.mEncoder setViewport:slice];
            drawBinLeaves(bin, context);
            [context.mEncoder setViewport:*context.mViewport];
            return;
        }
        drawBinLeaves(bin, context);
    }

    void SceneRenderer::drawBinLeaves(const osgUtil::RenderBin& bin, DrawContext& context)
    {
        // Same order as osgUtil::RenderBin::draw: negative bins, then this bin's leaves, then the rest.
        for (const auto& [number, child] : bin.getRenderBinList())
            if (number < 0)
                drawBin(*child, context);

        std::vector<const osgUtil::RenderLeaf*> leaves;
        leaves.reserve(bin.getRenderLeafList().size());
        for (const osgUtil::RenderLeaf* leaf : bin.getRenderLeafList())
            leaves.push_back(leaf);
        for (const osgUtil::StateGraph* graph : bin.getStateGraphList())
            for (const osg::ref_ptr<osgUtil::RenderLeaf>& leaf : graph->_leaves)
                leaves.push_back(leaf.get());

        if (bin.getSortMode() == osgUtil::RenderBin::SORT_BACK_TO_FRONT || bin.getSortCallback() != nullptr)
        {
            if (bin.getStage() != mRenderStage.get() || !drawWaterSortedLeaves(leaves, context))
                for (const osgUtil::RenderLeaf* leaf : leaves)
                    drawLeaf(*leaf, context);
        }
        else
        {
            // Apple GPUs remove hidden opaque fragments before shading them, but only for draws that cannot discard.
            // Draw solid geometry first, in state order, then alpha tested geometry front to back so depth testing
            // rejects what the solid geometry hides, then whatever blends or leaves depth alone, in its original
            // order.
            std::vector<const osgUtil::RenderLeaf*> solid;
            std::vector<const osgUtil::RenderLeaf*> tested;
            std::vector<const osgUtil::RenderLeaf*> rest;
            // Geometry that ignores the depth test, such as NIFs whose NiZBufferProperty disables it, is hidden or
            // shown only by what draws after it, so the bin keeps the order OpenGL would draw it in.
            bool keepOrder = false;
            for (const osgUtil::RenderLeaf* leaf : leaves)
            {
                if (leaf->_parent == nullptr || leaf->getDrawable() == nullptr
                    || leaf->getDrawable()->asGeometry() == nullptr)
                {
                    rest.push_back(leaf);
                    continue;
                }
                const ResolvedState& state = resolve(*leaf->_parent);
                const ShaderKind kind = state.mKind;
                if (!state.mDepthTest.mEnabled
                    || (state.mDepth.mValue != nullptr && state.mDepth.mValue->getFunction() == osg::Depth::ALWAYS))
                {
                    keepOrder = true;
                    break;
                }
                const bool writesDepth = state.mDepthTest.mEnabled
                    && (state.mDepth.mValue == nullptr || state.mDepth.mValue->getWriteMask());
                if (!writesDepth || state.mBlend.mEnabled || kind == ShaderKind::Water || kind == ShaderKind::Sky)
                    rest.push_back(leaf);
                else if (usesAlphaTest(state) || usesClipPlanes(state, kind))
                    tested.push_back(leaf);
                else
                    solid.push_back(leaf);
            }
            std::stable_sort(tested.begin(), tested.end(),
                [](const osgUtil::RenderLeaf* left, const osgUtil::RenderLeaf* right) {
                    return left->_depth < right->_depth;
                });
            if (keepOrder)
                for (const osgUtil::RenderLeaf* leaf : leaves)
                    drawLeaf(*leaf, context);
            else
                for (const auto* group : { &solid, &tested, &rest })
                    for (const osgUtil::RenderLeaf* leaf : *group)
                        drawLeaf(*leaf, context);
        }

        for (const auto& [number, child] : bin.getRenderBinList())
            if (number >= 0)
                drawBin(*child, context);
    }

    bool SceneRenderer::drawWaterSortedLeaves(
        const std::vector<const osgUtil::RenderLeaf*>& leaves, DrawContext& context)
    {
        const auto water = std::find_if(leaves.begin(), leaves.end(), [&](const osgUtil::RenderLeaf* leaf) {
            if (!leaf->_parent || !leaf->_modelview || !leaf->getDrawable())
                return false;
            const osg::Uniform* surface = resolve(*leaf->_parent).mWaterSurface.mValue;
            bool enabled = false;
            if (surface != nullptr)
                surface->get(enabled);
            return enabled;
        });
        if (water == leaves.end())
            return false;

        const osg::Matrixd& view = *mRenderStage->getInitialViewMatrix();
        const osg::Matrixd inverseView = osg::Matrixd::inverse(view);
        const osgUtil::RenderLeaf& waterLeaf = **water;
        const double height = (waterLeaf._modelview->getTrans() * inverseView).z();
        const bool underwater = inverseView.getTrans().z() < height;
        const double direction = underwater ? -1.0 : 1.0;
        // Match the offset used by the OpenGL water-aware bin to hide seams at the intersection.
        constexpr double clipOffset = 4.0;
        const double clipHeight = height - direction * clipOffset;
        osg::Plane nearPlane(0.0, 0.0, direction, -direction * clipHeight);
        nearPlane.transformProvidingInverse(inverseView);
        const osg::Vec4f nearClip(nearPlane.asVec4());

        struct TransparentLeaf
        {
            const osgUtil::RenderLeaf* mLeaf;
            bool mFarSide;
            bool mNearSide;
        };
        std::vector<TransparentLeaf> transparent;
        transparent.reserve(leaves.size() - 1);
        for (const osgUtil::RenderLeaf* leaf : leaves)
        {
            if (leaf == &waterLeaf || !leaf->_modelview || !leaf->getDrawable())
                continue;

            const osg::BoundingBox& bound = leaf->getDrawable()->getBoundingBox();
            if (!bound.valid())
            {
                transparent.push_back({ leaf, false, true });
                continue;
            }

            // Transform the plane into model space once. Its normal selects the two extrema of the box.
            const osg::Vec4d plane = *leaf->_modelview * nearPlane.asVec4();
            const unsigned high = (plane.x() >= 0.0 ? 1u : 0u) | (plane.y() >= 0.0 ? 2u : 0u)
                | (plane.z() >= 0.0 ? 4u : 0u);
            const auto distance = [&](unsigned corner) { return plane * osg::Vec4d(osg::Vec3d(bound.corner(corner)), 1); };
            transparent.push_back({ leaf, distance(high ^ 7u) < 0.0, distance(high) >= 0.0 });
        }

        // Keep the existing back-to-front order on each side. Clip intersecting geometry in both passes.
        for (const TransparentLeaf& entry : transparent)
            if (entry.mFarSide)
            {
                context.mWaterClipPlane = entry.mNearSide ? nearClip * -1.f : osg::Vec4f();
                drawLeaf(*entry.mLeaf, context);
            }
        context.mWaterClipPlane = osg::Vec4f();
        drawLeaf(waterLeaf, context);
        for (const TransparentLeaf& entry : transparent)
            if (entry.mNearSide)
            {
                context.mWaterClipPlane = entry.mFarSide ? nearClip : osg::Vec4f();
                drawLeaf(*entry.mLeaf, context);
            }
        context.mWaterClipPlane = osg::Vec4f();
        return true;
    }

    bool SceneRenderer::usesAlphaTest(const ResolvedState& state)
    {
        return state.mAlphaFunc.mValue != nullptr && state.mAlphaFunc.mValue->getFunction() != osg::AlphaFunc::ALWAYS;
    }

    bool SceneRenderer::usesClipPlanes(const ResolvedState& state, ShaderKind kind)
    {
        return (kind != ShaderKind::Sky && state.mPortalExitPlane.mValue != nullptr)
            || state.mPortalBodyPlane.mValue != nullptr;
    }

    void SceneRenderer::applyStateSet(ResolvedState& state, const osg::StateSet& stateSet)
    {
        for (const auto& [key, value] : stateSet.getAttributeList())
        {
            // Indexed attributes such as osg::ColorMaski and osg::BlendFunci target other render targets, which are
            // not used yet.
            if (key.second != 0)
                continue;
            const osg::StateAttribute* attribute = value.first.get();
            switch (key.first)
            {
                case osg::StateAttribute::PROGRAM:
                    applyAttribute<osg::Program>(state.mProgram, attribute, value.second);
                    break;
                case osg::StateAttribute::MATERIAL:
                    applyAttribute<SceneUtil::Material>(state.mMaterial, attribute, value.second);
                    break;
                case osg::StateAttribute::BLENDFUNC:
                    applyAttribute<osg::BlendFunc>(state.mBlendFunc, attribute, value.second);
                    break;
                case osg::StateAttribute::DEPTH:
                    applyAttribute<osg::Depth>(state.mDepth, attribute, value.second);
                    break;
                case osg::StateAttribute::CULLFACE:
                    applyAttribute<osg::CullFace>(state.mCullFace, attribute, value.second);
                    break;
                case osg::StateAttribute::ALPHAFUNC:
                    applyAttribute<osg::AlphaFunc>(state.mAlphaFunc, attribute, value.second);
                    break;
                case osg::StateAttribute::COLORMASK:
                    applyAttribute<osg::ColorMask>(state.mColorMask, attribute, value.second);
                    break;
                case osg::StateAttribute::POINT:
                    applyAttribute<osg::Point>(state.mPoint, attribute, value.second);
                    break;
                case osg::StateAttribute::FRONTFACE:
                    applyAttribute<osg::FrontFace>(state.mFrontFace, attribute, value.second);
                    break;
                case osg::StateAttribute::POLYGONOFFSET:
                    applyAttribute<osg::PolygonOffset>(state.mPolygonOffset, attribute, value.second);
                    break;
                default:
                    break;
            }
        }

        for (const auto& [mode, value] : stateSet.getModeList())
        {
            switch (mode)
            {
                case GL_BLEND:
                    applyMode(state.mBlend, value);
                    break;
                case GL_DEPTH_TEST:
                    applyMode(state.mDepthTest, value);
                    break;
                case GL_CULL_FACE:
                    applyMode(state.mCullFaceMode, value);
                    break;
                case GL_CLIP_PLANE0:
                    applyMode(state.mClipPlane0, value);
                    break;
                case GL_POLYGON_OFFSET_FILL:
                    applyMode(state.mPolygonOffsetFill, value);
                    break;
                case GL_DEPTH_CLAMP:
                    applyMode(state.mDepthClamp, value);
                    break;
                default:
                    break;
            }
        }

        const osg::StateSet::TextureAttributeList& textures = stateSet.getTextureAttributeList();
        for (std::size_t unit = 0; unit < std::min(textures.size(), sNumTextureUnits); ++unit)
        {
            const auto texture
                = textures[unit].find(osg::StateAttribute::TypeMemberPair(osg::StateAttribute::TEXTURE, 0));
            if (texture != textures[unit].end())
                applyAttribute<osg::Texture>(
                    state.mTextures[unit], texture->second.first.get(), texture->second.second);
            if (unit >= sNumMaterialUnits)
                continue;
            const auto type
                = textures[unit].find(osg::StateAttribute::TypeMemberPair(SceneUtil::TextureType::AttributeType, 0));
            if (type != textures[unit].end())
                applyAttribute<SceneUtil::TextureType>(
                    state.mTextureTypes[unit], type->second.first.get(), type->second.second);
        }

        if (const osg::Referenced* userData = stateSet.getUserData())
            if (const auto* lights = dynamic_cast<const SceneUtil::ViewPointLights*>(userData))
                state.mPointLights = lights;

        for (const auto& [name, value] : stateSet.getUniformList())
            if (Slot<osg::Uniform>* slot = getUniformSlot(state, getUniformKey(name)))
                applyAttribute<osg::Uniform>(*slot, value.first.get(), value.second);
    }

    SceneRenderer::UniformKey SceneRenderer::getUniformKey(const std::string& name)
    {
        // Matching names is the costly part of applying a StateSet, so each distinct name is matched once.
        const auto found = mUniformKeys.find(name);
        if (found != mUniformKeys.end())
            return found->second;

        UniformKey key;
        const auto indexed = [&](std::string_view prefix, std::size_t count, UniformName uniform) {
            if (const auto index = getUniformIndex(name, prefix, count))
            {
                key = { uniform, static_cast<std::uint8_t>(*index) };
                return true;
            }
            return false;
        };
        static const std::pair<std::string_view, UniformKey> named[] = {
            { "metalPortalSunDirection", { UniformName::PortalEnvironment, 0 } },
            { "metalPortalSunDiffuse", { UniformName::PortalEnvironment, 1 } },
            { "metalPortalSunAmbient", { UniformName::PortalEnvironment, 2 } },
            { "metalPortalFogColor", { UniformName::PortalEnvironment, 3 } },
            { "metalPortalFogRange", { UniformName::PortalEnvironment, 4 } },
            { "metalPortalExitPlane", { UniformName::PortalExitPlane } },
            { "metalPortalBodyPlane", { UniformName::PortalBodyPlane } },
            { "sun.position", { UniformName::SunPosition } },
            { "sun.diffuse", { UniformName::SunDiffuse } },
            { "sun.ambient", { UniformName::SunAmbient } },
            { "sun.specular", { UniformName::SunSpecular } },
            { "fog.end", { UniformName::FogEnd } },
            { "maximumShadowMapDistance", { UniformName::MaximumShadowMapDistance } },
            { "shadowFadeStart", { UniformName::ShadowFadeStart } },
            { "useDiffuseMapForShadowAlpha", { UniformName::UseDiffuseMapForShadowAlpha } },
            { "waterSurface", { UniformName::WaterSurface } },
            { "alphaTestShadows", { UniformName::AlphaTestShadows } },
            { "envMapColor", { UniformName::EnvMapColor } },
            { "bumpMapMatrix", { UniformName::BumpMapMatrix } },
            { "envMapLumaBias", { UniformName::EnvMapLumaBias } },
            { "alpha", { UniformName::Alpha } },
            { "actorFade", { UniformName::ActorFade } },
            { "nodePosition", { UniformName::NodePosition } },
            { "playerPos", { UniformName::PlayerPosition } },
            { "rainIntensity", { UniformName::RainIntensity } },
            { "alphaRef", { UniformName::AlphaRef } },
            { "pass", { UniformName::SkyPass } },
            { "diffuseColor", { UniformName::SkyColor } },
            { "opacity", { UniformName::SkyOpacity } },
            { "moonBlend", { UniformName::MoonBlend } },
            { "atmosphereFade", { UniformName::AtmosphereFade } },
        };
        if (!indexed("texMat", sNumMaterialUnits, UniformName::TexMatrix)
            && !indexed("shadowTexture", sMaxShadowMaps, UniformName::ShadowTextureUnit)
            && !indexed("shadowSpaceMatrix", sMaxShadowMaps, UniformName::ShadowSpaceMatrix)
            && !indexed("validRegionMatrix", sMaxShadowMaps, UniformName::ValidRegionMatrix))
        {
            for (const auto& [candidate, candidateKey] : named)
                if (name == candidate)
                {
                    key = candidateKey;
                    break;
                }
        }
        mUniformKeys.emplace(name, key);
        return key;
    }

    SceneRenderer::Slot<osg::Uniform>* SceneRenderer::getUniformSlot(ResolvedState& state, UniformKey key)
    {
        switch (key.mName)
        {
            case UniformName::None:
                return nullptr;
            case UniformName::PortalEnvironment:
                return &state.mPortalEnvironment[key.mIndex];
            case UniformName::PortalExitPlane:
                return &state.mPortalExitPlane;
            case UniformName::PortalBodyPlane:
                return &state.mPortalBodyPlane;
            case UniformName::SunPosition:
                return &state.mSunPosition;
            case UniformName::SunDiffuse:
                return &state.mSunDiffuse;
            case UniformName::SunAmbient:
                return &state.mSunAmbient;
            case UniformName::SunSpecular:
                return &state.mSunSpecular;
            case UniformName::FogEnd:
                return &state.mFogEnd;
            case UniformName::TexMatrix:
                return &state.mTexMatrices[key.mIndex];
            case UniformName::ShadowTextureUnit:
                return &state.mShadowTextureUnits[key.mIndex];
            case UniformName::ShadowSpaceMatrix:
                return &state.mShadowSpaceMatrices[key.mIndex];
            case UniformName::ValidRegionMatrix:
                return &state.mValidRegionMatrices[key.mIndex];
            case UniformName::MaximumShadowMapDistance:
                return &state.mMaximumShadowMapDistance;
            case UniformName::ShadowFadeStart:
                return &state.mShadowFadeStart;
            case UniformName::UseDiffuseMapForShadowAlpha:
                return &state.mUseDiffuseMapForShadowAlpha;
            case UniformName::WaterSurface:
                return &state.mWaterSurface;
            case UniformName::AlphaTestShadows:
                return &state.mAlphaTestShadows;
            case UniformName::EnvMapColor:
                return &state.mEnvMapColor;
            case UniformName::BumpMapMatrix:
                return &state.mBumpMapMatrix;
            case UniformName::EnvMapLumaBias:
                return &state.mEnvMapLumaBias;
            case UniformName::Alpha:
                return &state.mAlpha;
            case UniformName::ActorFade:
                return &state.mActorFade;
            case UniformName::NodePosition:
                return &state.mNodePosition;
            case UniformName::PlayerPosition:
                return &state.mPlayerPosition;
            case UniformName::RainIntensity:
                return &state.mRainIntensity;
            case UniformName::AlphaRef:
                return &state.mAlphaRef;
            case UniformName::SkyPass:
                return &state.mSkyPass;
            case UniformName::SkyColor:
                return &state.mSkyColor;
            case UniformName::SkyOpacity:
                return &state.mSkyOpacity;
            case UniformName::MoonBlend:
                return &state.mMoonBlend;
            case UniformName::AtmosphereFade:
                return &state.mAtmosphereFade;
        }
        return nullptr;
    }

    const SceneRenderer::ResolvedState& SceneRenderer::resolve(const osgUtil::StateGraph& graph)
    {
        const auto found = mResolvedStates.find(&graph);
        if (found != mResolvedStates.end())
            return found->second;

        ResolvedState state = graph._parent != nullptr ? resolve(*graph._parent) : ResolvedState{};
        if (const osg::StateSet* stateSet = graph.getStateSet())
            applyStateSet(state, *stateSet);
        finishState(state);

        return mResolvedStates.emplace(&graph, std::move(state)).first->second;
    }

    void SceneRenderer::finishState(ResolvedState& state)
    {
        state.mKind = getShaderKind(state.mProgram.mValue);
        state.mBinding = getMaterialBinding(state, state.mKind);
    }

    SceneRenderer::MaterialBinding SceneRenderer::getMaterialBinding(const ResolvedState& state, ShaderKind kind)
    {
        MaterialBinding binding;
        // Terrain, the sky and the global map use unit 0 and 1 in their own ways.
        if (kind != ShaderKind::Lit)
        {
            binding.mBlendMapUnit = 1;
            return binding;
        }

        // Identify each unit's texture as the ShaderVisitor does.
        static const std::map<std::string_view, std::pair<int, std::uint32_t>> mapSlots = {
            { "darkMap", { MetalMapSlotDark, MetalMapDark } },
            { "detailMap", { MetalMapSlotDetail, MetalMapDetail } },
            { "decalMap", { MetalMapSlotDecal, MetalMapDecal } },
            { "emissiveMap", { MetalMapSlotEmissive, MetalMapEmissive } },
            { "normalMap", { MetalMapSlotNormal, MetalMapNormal } },
            { "normalHeightMap", { MetalMapSlotNormal, MetalMapNormal | MetalMapNormalHeight } },
            { "bumpMap", { MetalMapSlotBump, MetalMapBump } },
            { "specularMap", { MetalMapSlotSpecular, MetalMapSpecular } },
            { "glossMap", { MetalMapSlotGloss, MetalMapGloss } },
        };
        binding.mDiffuseUnit = -1;
        for (std::size_t unit = 0; unit < sNumMaterialUnits; ++unit)
        {
            const osg::Texture* texture = state.mTextures[unit].mValue;
            if (texture == nullptr)
                continue;
            const SceneUtil::TextureType* typeAttribute = state.mTextureTypes[unit].mValue;
            const std::string& type = typeAttribute != nullptr ? typeAttribute->getName() : texture->getName();
            const int textureUnit = static_cast<int>(unit);
            if (type == "envMap")
            {
                binding.mEnvUnit = textureUnit;
                binding.mMaps |= MetalMapEnv;
            }
            else if (const auto slot = mapSlots.find(type); slot != mapSlots.end())
            {
                binding.mMapUnits[slot->second.first] = textureUnit;
                binding.mMaps |= slot->second.second;
            }
            else if (binding.mDiffuseUnit < 0 && (type == "diffuseMap" || unit == 0))
                binding.mDiffuseUnit = textureUnit;
        }

        if (binding.mMaps & MetalMapNormal)
        {
            // Two-channel normal maps, such as BC5, store only x and y.
            const osg::Texture* normalMap = state.mTextures[binding.mMapUnits[MetalMapSlotNormal]].mValue;
            const osg::Image* image = normalMap->getNumImages() > 0 ? normalMap->getImage(0) : nullptr;
            if (image != nullptr)
            {
                const GLenum format = SceneUtil::computeUnsizedPixelFormat(image->getPixelFormat());
                if (format == GL_RG || format == GL_RG_INTEGER)
                {
                    binding.mMaps |= MetalMapReconstructNormalZ;
                    binding.mMaps &= ~static_cast<std::uint32_t>(MetalMapNormalHeight);
                }
            }
        }
        if ((binding.mMaps & MetalMapEnv) && Settings::shaders().mApplyLightingToEnvironmentMaps)
            binding.mMaps |= MetalMapPreLightEnv;
        return binding;
    }

    SceneRenderer::ShaderKind SceneRenderer::getShaderKind(const osg::Program* program)
    {
        if (program == nullptr)
            return ShaderKind::Lit;

        const auto found = mShaderKinds.find(program);
        if (found != mShaderKinds.end())
            return found->second;

        if (program->getName() == "World portal")
            return ShaderKind::Portal;

        // ShaderManager names shaders "<counter> <template name>".
        ShaderKind kind = ShaderKind::Lit;
        for (unsigned i = 0; i < program->getNumShaders(); ++i)
        {
            const std::string_view name = program->getShader(i)->getName();
            if (name.find("shadowcasting") != std::string_view::npos)
                kind = ShaderKind::ShadowCast;
            else if (name.find("terrain_composite") != std::string_view::npos)
                kind = ShaderKind::TerrainComposite;
            else if (name.find("terrain") != std::string_view::npos)
                kind = ShaderKind::Terrain;
            else if (name.find("globalmap") != std::string_view::npos)
                kind = ShaderKind::GlobalMap;
            else if (name.find("water") != std::string_view::npos)
                kind = ShaderKind::Water;
            else if (name.find("sky") != std::string_view::npos)
                kind = ShaderKind::Sky;
            else if (name.find("nolighting") != std::string_view::npos || name.find("debug") != std::string_view::npos)
                kind = ShaderKind::Unlit;
        }

        mShaderKinds.emplace(program, kind);
        return kind;
    }

    id<MTLFunction> SceneRenderer::getVertexFunction(const PipelineKey& key)
    {
        const bool shadow = key.mShaderMode == MetalShaderModeShadowCast;
        const bool shadowAlpha = shadow && key.mAlphaTest;
        const auto variant
            = std::make_tuple(key.mShaderMode, key.mPoints, key.mMaps, key.mUVChannels, shadowAlpha, key.mSkinned);
        const auto found = mVertexFunctions.find(variant);
        if (found != mVertexFunctions.end())
            return found->second;

        MTLFunctionConstantValues* constants = [MTLFunctionConstantValues new];
        [constants setConstantValue:&key.mShaderMode type:MTLDataTypeInt atIndex:MetalFunctionConstantShaderMode];
        [constants setConstantValue:&key.mMaps type:MTLDataTypeUInt atIndex:MetalFunctionConstantMaps];
        [constants setConstantValue:&key.mUVChannels type:MTLDataTypeInt atIndex:MetalFunctionConstantUVChannels];
        [constants setConstantValue:&shadowAlpha type:MTLDataTypeBool atIndex:MetalFunctionConstantAlphaTest];
        [constants setConstantValue:&key.mSkinned type:MTLDataTypeBool atIndex:MetalFunctionConstantSkinned];
        id<MTLFunction> function;
        if (shadow)
            function = getShaderFunction(mLibrary, key.mPoints ? "shadowPointVertex" : "shadowVertex", constants);
        else if (key.mShaderMode == MetalShaderModeWater)
            function = getShaderFunction(mLibrary, "waterVertex");
        else
            function = getShaderFunction(mLibrary, key.mPoints ? "worldPointVertex" : "worldVertex", constants);
        mVertexFunctions.emplace(variant, function);
        return function;
    }

    id<MTLFunction> SceneRenderer::getFragmentFunction(const PipelineKey& key)
    {
        // Shadow casters whose alpha does not matter only write depth.
        if (key.mShaderMode == MetalShaderModeShadowCast && !key.mAlphaTest)
            return nil;

        const bool normalsOutput = key.mNormalsFormat != MTLPixelFormatInvalid;
        const auto variant = std::make_tuple(key.mAlphaTest, key.mClipPlanes, key.mShaderMode, key.mLit,
            key.mPointLights, key.mMaps, key.mUVChannels, key.mShadowMaps, normalsOutput);
        const auto found = mFragmentFunctions.find(variant);
        if (found != mFragmentFunctions.end())
            return found->second;

        MTLFunctionConstantValues* constants = [MTLFunctionConstantValues new];
        [constants setConstantValue:&key.mAlphaTest type:MTLDataTypeBool atIndex:MetalFunctionConstantAlphaTest];
        [constants setConstantValue:&key.mClipPlanes type:MTLDataTypeBool atIndex:MetalFunctionConstantClipPlanes];
        [constants setConstantValue:&key.mShaderMode type:MTLDataTypeInt atIndex:MetalFunctionConstantShaderMode];
        [constants setConstantValue:&key.mLit type:MTLDataTypeBool atIndex:MetalFunctionConstantLit];
        [constants setConstantValue:&key.mPointLights type:MTLDataTypeBool atIndex:MetalFunctionConstantPointLights];
        [constants setConstantValue:&key.mMaps type:MTLDataTypeUInt atIndex:MetalFunctionConstantMaps];
        [constants setConstantValue:&key.mUVChannels type:MTLDataTypeInt atIndex:MetalFunctionConstantUVChannels];
        [constants setConstantValue:&key.mShadowMaps type:MTLDataTypeInt atIndex:MetalFunctionConstantShadowMaps];
        [constants setConstantValue:&normalsOutput type:MTLDataTypeBool atIndex:MetalFunctionConstantNormalsOutput];
        id<MTLFunction> function;
        if (key.mShaderMode == MetalShaderModeWater)
            function = getShaderFunction(mLibrary, "waterFragment");
        else if (key.mShaderMode == MetalShaderModeShadowCast)
            function = getShaderFunction(mLibrary, "shadowCastFragment", constants);
        else
            function = getShaderFunction(mLibrary, "worldFragment", constants);
        mFragmentFunctions.emplace(variant, function);
        return function;
    }

    id<MTLRenderPipelineState> SceneRenderer::getPipeline(const PipelineKey& key)
    {
        // Consecutive draws mostly share a pipeline, and comparing for equality is cheaper than searching the map.
        if (mLastPipeline != nil && key == mLastPipelineKey)
            return mLastPipeline;
        const auto found = mPipelines.find(key);
        if (found != mPipelines.end())
        {
            mLastPipelineKey = key;
            mLastPipeline = found->second;
            return found->second;
        }

        MTLVertexDescriptor* vertexDescriptor = [MTLVertexDescriptor vertexDescriptor];
        for (std::size_t i = 0; i < sNumAttributes; ++i)
        {
            const VertexAttributeKey& attribute = key.mAttributes[i];
            if (attribute.mFormat == MTLVertexFormatInvalid)
                continue;
            const NSUInteger bufferIndex = sFirstVertexBuffer - i;
            vertexDescriptor.attributes[i].format = attribute.mFormat;
            vertexDescriptor.attributes[i].offset = 0;
            vertexDescriptor.attributes[i].bufferIndex = bufferIndex;
            vertexDescriptor.layouts[bufferIndex].stride = attribute.mStride;
            if (attribute.mConstant)
            {
                vertexDescriptor.layouts[bufferIndex].stepFunction = MTLVertexStepFunctionConstant;
                vertexDescriptor.layouts[bufferIndex].stepRate = 0;
            }
        }

        MTLRenderPipelineDescriptor* descriptor = [MTLRenderPipelineDescriptor new];
        descriptor.label = @"Scene";
        descriptor.vertexFunction = getVertexFunction(key);
        descriptor.fragmentFunction = getFragmentFunction(key);
        descriptor.vertexDescriptor = vertexDescriptor;
        descriptor.depthAttachmentPixelFormat = key.mDepthFormat;

        MTLRenderPipelineColorAttachmentDescriptor* color = descriptor.colorAttachments[0];
        color.pixelFormat = key.mColorFormat;
        color.writeMask = static_cast<MTLColorWriteMask>(key.mColorMask);
        // Depth-only passes, such as shadow maps, have no color to blend.
        color.blendingEnabled = key.mBlend && key.mColorFormat != MTLPixelFormatInvalid;
        if (key.mNormalsFormat != MTLPixelFormatInvalid)
        {
            // Only opaque surfaces write normals, as when OpenGL disables blending on that attachment.
            MTLRenderPipelineColorAttachmentDescriptor* normals = descriptor.colorAttachments[1];
            normals.pixelFormat = key.mNormalsFormat;
            normals.writeMask = !key.mBlend && key.mShaderMode == MetalShaderModeSurface ? MTLColorWriteMaskAll
                                                                                         : MTLColorWriteMaskNone;
        }
        color.sourceRGBBlendFactor = toBlendFactor(key.mSource);
        color.destinationRGBBlendFactor = toBlendFactor(key.mDestination);
        color.sourceAlphaBlendFactor = toBlendFactor(key.mSourceAlpha);
        color.destinationAlphaBlendFactor = toBlendFactor(key.mDestinationAlpha);

        NSError* error = nil;
        id<MTLRenderPipelineState> pipeline = [mDevice newRenderPipelineStateWithDescriptor:descriptor error:&error];
        if (pipeline == nil)
            throw std::runtime_error(
                std::string("Failed to create scene pipeline: ") + error.localizedDescription.UTF8String);

        mPipelines.emplace(key, pipeline);
        return pipeline;
    }

    id<MTLDepthStencilState> SceneRenderer::getDepthState(unsigned function, bool write)
    {
        const auto key = std::make_pair(function, write);
        const auto found = mDepthStates.find(key);
        if (found != mDepthStates.end())
            return found->second;

        MTLDepthStencilDescriptor* descriptor = [MTLDepthStencilDescriptor new];
        descriptor.depthCompareFunction = toCompareFunction(function);
        descriptor.depthWriteEnabled = write;
        id<MTLDepthStencilState> state = [mDevice newDepthStencilStateWithDescriptor:descriptor];
        mDepthStates.emplace(key, state);
        return state;
    }

    const SceneRenderer::LightClusters& SceneRenderer::getLightClusters(const SceneUtil::ViewPointLights& lights,
        const osg::RefMatrix& projection, bool flipY, FrameAllocator& allocator)
    {
        auto [found, inserted] = mLightClusters.try_emplace(std::make_tuple(&lights, &projection, flipY));
        LightClusters& clusters = found->second;
        if (!inserted)
            return clusters;

        // The shader finds a fragment's tile from its clip position, which is flipped in render targets.
        const std::optional<LightClusterData> data = binLightClusters(lights.mLights, projection,
            flipY ? projection * sRenderTargetFlip : osg::Matrixd(projection), lights.mClusterFar);
        if (!data)
            return clusters;

        const auto upload = [&](const void* source, std::size_t size) {
            const FrameAllocator::Allocation allocation = allocator.allocate(size);
            std::memcpy(allocation.mData, source, size);
            return BufferRange{ allocation.mBuffer, allocation.mOffset };
        };
        clusters.mValid = true;
        clusters.mLights = upload(lights.mLights.data(), lights.mLights.size() * sizeof(SceneUtil::PointLight));
        clusters.mGrid = upload(data->mGrid.data(), data->mGrid.size() * sizeof(std::uint32_t));
        clusters.mIndices = upload(data->mIndices.data(), data->mIndices.size() * sizeof(std::uint32_t));
        clusters.mDepthParams = osg::Vec4f(data->mNear, data->mFar, data->mSliceScale, 0.f);
        return clusters;
    }

    void SceneRenderer::drawLeaf(const osgUtil::RenderLeaf& leaf, DrawContext& context)
    {
        const osg::Drawable* drawable = leaf.getDrawable();
        if (drawable == nullptr || leaf._parent == nullptr || !leaf._modelview || !leaf._projection)
            return;

        const ResolvedState& state = resolve(*leaf._parent);
        if (context.mCaptureOpaque != nullptr && !context.mOpaqueCaptured
            && state.mKind == ShaderKind::Water)
        {
            // Water refracts the scene drawn so far. Copy it before the first water draw, then continue the pass.
            [context.mEncoder popDebugGroup];
            id<MTLRenderCommandEncoder> encoder = (*context.mCaptureOpaque)(context.mOpaqueColor, context.mOpaqueDepth);
            context.beginEncoder(encoder, context.mWinding);
            context.mOpaqueCaptured = true;
            [context.mEncoder pushDebugGroup:@"Scene"];
        }

        const osg::Matrixd projection = context.mFlipY ? *leaf._projection * sRenderTargetFlip : *leaf._projection;
        context.mProjection = leaf._projection.get();
        // Whether the water shows at all decides whether its reflection is worth rendering in the next frames.
        const bool countWater = state.mKind == ShaderKind::Water && context.mWaterVisibilityOffset.has_value();
        if (countWater)
        {
            [context.mEncoder setVisibilityResultMode:MTLVisibilityResultModeBoolean
                                               offset:*context.mWaterVisibilityOffset];
            context.mWaterDrawn = true;
        }
        // A portal surface clamps depth instead of being cut by the near plane (GL_DEPTH_CLAMP), so it covers the
        // opening until the eye crosses. Clamped, it would sit at the nearest depth, over the first-person slice:
        // keep its depth range just below that slice.
        const bool portalRange = state.mKind == ShaderKind::Portal && context.mViewport;
        if (portalRange)
        {
            MTLViewport range = *context.mViewport;
            range.zfar = 1.0 - 2.0 * sFirstPersonDepthSlice;
            [context.mEncoder setViewport:range];
        }
        if (const osg::Geometry* geometry = drawable->asGeometry())
            drawGeometry(*geometry, state, *leaf._modelview, projection, context);
        else if (const auto* particles = dynamic_cast<const osgParticle::ParticleSystem*>(drawable))
            drawParticles(*particles, state, *leaf._modelview, projection, context);
        if (countWater)
            [context.mEncoder setVisibilityResultMode:MTLVisibilityResultModeDisabled
                                               offset:*context.mWaterVisibilityOffset];
        if (portalRange)
            [context.mEncoder setViewport:*context.mViewport];
    }

    bool SceneRenderer::prepareDraw(const ResolvedState& state, const MaterialBinding& binding,
        const std::array<int, sNumMapSlots>& mapChannels, PipelineKey& pipelineKey, bool hasVertexColors,
        const osg::Matrixd& modelView, const osg::Matrixd& projection, DrawContext& context)
    {
        const ShaderKind kind = state.mKind;

        int skyPass = 0;
        if (kind == ShaderKind::Sky && state.mSkyPass.mValue != nullptr)
            state.mSkyPass.mValue->get(skyPass);
        if (skyPass == sSunflashQueryPass)
            return false;

        pipelineKey.mColorFormat = context.mColorFormat;
        pipelineKey.mDepthFormat = context.mDepthFormat;
        pipelineKey.mNormalsFormat = context.mNormalsFormat;

        if (state.mColorMask.mValue != nullptr)
        {
            const osg::ColorMask& mask = *state.mColorMask.mValue;
            pipelineKey.mColorMask = (mask.getRedMask() ? MTLColorWriteMaskRed : 0)
                | (mask.getGreenMask() ? MTLColorWriteMaskGreen : 0) | (mask.getBlueMask() ? MTLColorWriteMaskBlue : 0)
                | (mask.getAlphaMask() ? MTLColorWriteMaskAlpha : 0);
        }

        pipelineKey.mBlend = state.mBlend.mEnabled || kind == ShaderKind::Water;
        pipelineKey.mSource = pipelineKey.mSourceAlpha = osg::BlendFunc::SRC_ALPHA;
        pipelineKey.mDestination = pipelineKey.mDestinationAlpha = osg::BlendFunc::ONE_MINUS_SRC_ALPHA;
        if (state.mBlendFunc.mValue != nullptr && kind != ShaderKind::Water)
        {
            pipelineKey.mSource = state.mBlendFunc.mValue->getSource();
            pipelineKey.mDestination = state.mBlendFunc.mValue->getDestination();
            pipelineKey.mSourceAlpha = state.mBlendFunc.mValue->getSourceAlpha();
            pipelineKey.mDestinationAlpha = state.mBlendFunc.mValue->getDestinationAlpha();
        }

        // Only draws that can reject fragments use a fragment variant that discards. The stage's ClipNode plane
        // applies where GL_CLIP_PLANE0 is enabled, unless a portal plane takes its place.
        const bool stageClip
            = state.mClipPlane0.mEnabled && context.mClipPlane.has_value() && state.mPortalExitPlane.mValue == nullptr;
        // Shadow casters may also discard translucent fragments.
        bool alphaTestShadows = false;
        bool useDiffuseMapForShadowAlpha = true;
        if (kind == ShaderKind::ShadowCast)
        {
            if (state.mAlphaTestShadows.mValue != nullptr)
                state.mAlphaTestShadows.mValue->get(alphaTestShadows);
            if (state.mUseDiffuseMapForShadowAlpha.mValue != nullptr)
                state.mUseDiffuseMapForShadowAlpha.mValue->get(useDiffuseMapForShadowAlpha);
        }
        pipelineKey.mAlphaTest = usesAlphaTest(state) || alphaTestShadows;
        pipelineKey.mClipPlanes
            = usesClipPlanes(state, kind) || stageClip || context.mWaterClipPlane != osg::Vec4f();

        pipelineKey.mShaderMode = kind == ShaderKind::Sky ? MetalShaderModeSky
            : kind == ShaderKind::Portal                  ? MetalShaderModePortal
            : kind == ShaderKind::Water                   ? MetalShaderModeWater
            : kind == ShaderKind::ShadowCast              ? MetalShaderModeShadowCast
                                                          : MetalShaderModeSurface;
        const bool lit = kind == ShaderKind::Lit || kind == ShaderKind::Terrain;
        pipelineKey.mLit = lit;
        const LightClusters* clusters = nullptr;
        if (lit && state.mPointLights != nullptr && !state.mPointLights->mLights.empty()
            && context.mProjection != nullptr)
        {
            clusters = &getLightClusters(*state.mPointLights, *context.mProjection, context.mFlipY, context.mAllocator);
            if (!clusters->mValid)
                clusters = nullptr;
        }
        pipelineKey.mPointLights = clusters != nullptr;
        ShadowMaps shadowMaps{};
        const int shadowCount = lit ? getShadowMaps(state, context, shadowMaps) : 0;
        pipelineKey.mShadowMaps = shadowCount;

        id<MTLRenderPipelineState> pipeline = getPipeline(pipelineKey);
        if (pipeline != context.mBoundPipeline)
        {
            [context.mEncoder setRenderPipelineState:pipeline];
            context.mBoundPipeline = pipeline;
        }

        // Disabling the depth test also disables depth writes, as in OpenGL.
        const bool depthTest = state.mDepthTest.mEnabled && context.mDepthFormat != MTLPixelFormatInvalid;
        const unsigned depthFunction
            = !depthTest ? GL_ALWAYS : (state.mDepth.mValue ? state.mDepth.mValue->getFunction() : GL_LESS);
        const bool depthWrite = depthTest && (state.mDepth.mValue ? state.mDepth.mValue->getWriteMask() : true);
        id<MTLDepthStencilState> depthState = getDepthState(depthFunction, depthWrite);
        if (depthState != context.mBoundDepthState)
        {
            [context.mEncoder setDepthStencilState:depthState];
            context.mBoundDepthState = depthState;
        }

        // Polygon offset pushes depth away from the eye, which is toward 0 in reversed depth.
        osg::Vec2f depthBias;
        if (state.mPolygonOffsetFill.mEnabled && state.mPolygonOffset.mValue != nullptr)
            depthBias = osg::Vec2f(-state.mPolygonOffset.mValue->getUnits(), -state.mPolygonOffset.mValue->getFactor());
        if (depthBias != context.mBoundDepthBias)
        {
            [context.mEncoder setDepthBias:depthBias.x() slopeScale:depthBias.y() clamp:0];
            context.mBoundDepthBias = depthBias;
        }
        const MTLDepthClipMode depthClipMode = state.mDepthClamp.mEnabled ? MTLDepthClipModeClamp : MTLDepthClipModeClip;
        if (depthClipMode != context.mBoundDepthClipMode)
        {
            [context.mEncoder setDepthClipMode:depthClipMode];
            context.mBoundDepthClipMode = depthClipMode;
        }

        MTLCullMode cullMode = MTLCullModeNone;
        if (state.mCullFaceMode.mEnabled)
        {
            const osg::CullFace::Mode mode
                = state.mCullFace.mValue ? state.mCullFace.mValue->getMode() : osg::CullFace::BACK;
            if (mode == osg::CullFace::FRONT_AND_BACK)
                return false;
            cullMode = mode == osg::CullFace::FRONT ? MTLCullModeFront : MTLCullModeBack;
        }
        if (cullMode != context.mBoundCullMode)
        {
            [context.mEncoder setCullMode:cullMode];
            context.mBoundCullMode = cullMode;
        }

        // Mirrored views, such as water reflections, flip the front face.
        MTLWinding winding = context.mWinding;
        if (state.mFrontFace.mValue != nullptr && state.mFrontFace.mValue->getMode() == osg::FrontFace::CLOCKWISE)
            winding = winding == MTLWindingClockwise ? MTLWindingCounterClockwise : MTLWindingClockwise;
        if (winding != context.mBoundWinding)
        {
            [context.mEncoder setFrontFacingWinding:winding];
            context.mBoundWinding = winding;
        }

        if (kind == ShaderKind::Water)
        {
            bindWater(state, modelView, projection, context);
            return true;
        }

        // Opaque shadow casters need only the transform (and point size). In particular, do not upload or bind
        // material textures or prepare the world lighting for every object in every cascade.
        if (kind == ShaderKind::ShadowCast && !pipelineKey.mAlphaTest)
        {
            DrawUniforms uniforms{};
            uniforms.mModelViewProjection = modelView * reverseDepthProjection(projection);
            uniforms.mMaterialParams.y() = state.mPoint.mValue != nullptr ? state.mPoint.mValue->getSize() : 1.f;
            context.setUniforms(&uniforms, sizeof(uniforms));
            return true;
        }

        DrawUniforms uniforms{};
        uniforms.mSunDirection = mFrame.mSunDirection;
        uniforms.mSunDiffuse = mFrame.mSunDiffuse;
        uniforms.mSunAmbient = mFrame.mSunAmbient;
        uniforms.mFogColor = mFrame.mFogColor;
        uniforms.mFogRange = mFrame.mFogRange;
        if (state.mSunPosition.mValue != nullptr)
        {
            osg::Vec4f position;
            state.mSunPosition.mValue->get(position);
            osg::Vec3f direction(position.x(), position.y(), position.z());
            if (direction.normalize() > 0.f)
                uniforms.mSunDirection = osg::Vec4f(direction, 0.f);
        }
        if (state.mSunDiffuse.mValue != nullptr)
            state.mSunDiffuse.mValue->get(uniforms.mSunDiffuse);
        if (state.mSunAmbient.mValue != nullptr)
            state.mSunAmbient.mValue->get(uniforms.mSunAmbient);
        // SceneUtil::disableFog moves the fog out of reach, as for the local map and character previews. Otherwise
        // the frame's fog applies, which also covers underwater fog.
        float fogEnd = 0.f;
        if (state.mFogEnd.mValue != nullptr && state.mFogEnd.mValue->get(fogEnd) && fogEnd >= sDisabledFogDistance)
            uniforms.mFogRange = osg::Vec4f(fogEnd, fogEnd, 0.f, 0.f);
        osg::Vec4f* environment[] = { &uniforms.mSunDirection, &uniforms.mSunDiffuse, &uniforms.mSunAmbient,
            &uniforms.mFogColor, &uniforms.mFogRange };
        for (std::size_t i = 0; i < state.mPortalEnvironment.size(); ++i)
            if (state.mPortalEnvironment[i].mValue != nullptr)
                state.mPortalEnvironment[i].mValue->get(*environment[i]);
        uniforms.mModelView = modelView;
        // OSG retains its original projection for culling; only the GPU projection uses reversed depth.
        uniforms.mModelViewProjection = modelView * reverseDepthProjection(projection);
        const int diffuseUnit = std::max(binding.mDiffuseUnit, 0);
        const int blendMapUnit = binding.mBlendMapUnit >= 0 ? binding.mBlendMapUnit : 1;
        if (const osg::Uniform* matrix = state.mTexMatrices[diffuseUnit].mValue)
            matrix->get(uniforms.mDiffuseTexMatrix);
        if (const osg::Uniform* matrix = state.mTexMatrices[blendMapUnit].mValue)
            matrix->get(uniforms.mBlendMapTexMatrix);

        // Only these shaders read a second texture unit as a coverage mask (the moon's circle mask on the sky); others use
        // it for detail or glow maps. Without the mask, a moon samples the opaque fallback and draws its whole square.
        const bool usesBlendMap = kind == ShaderKind::Terrain || kind == ShaderKind::TerrainComposite
            || kind == ShaderKind::GlobalMap || kind == ShaderKind::Sky;
        // Vertex colors only take part through the material's color mode. Without a material, they are the color.
        SceneUtil::VertexColorModes colorMode
            = hasVertexColors ? SceneUtil::VertexColorModes::AmbientAndDiffuse : SceneUtil::VertexColorModes::None;
        if (const SceneUtil::Material* material = state.mMaterial.mValue)
        {
            uniforms.mMaterialDiffuse = material->getDiffuse();
            uniforms.mMaterialAmbient = material->getAmbient();
            uniforms.mMaterialEmission = material->getEmission();
            uniforms.mMaterialParams = osg::Vec4f(material->getEmissiveMultiplier(), 0.f, 0.f, 0.f);
            uniforms.mMaterialParams.w() = material->getSpecularStrength();
            const osg::Vec4f specular = material->getSpecular();
            uniforms.mMaterialSpecular
                = osg::Vec4f(specular.x(), specular.y(), specular.z(), material->getShininess());
            colorMode = hasVertexColors ? material->getVertexColorMode() : SceneUtil::VertexColorModes::None;
        }
        else
        {
            uniforms.mMaterialDiffuse = osg::Vec4f(1.f, 1.f, 1.f, 1.f);
            uniforms.mMaterialAmbient = osg::Vec4f(1.f, 1.f, 1.f, 1.f);
            uniforms.mMaterialEmission = osg::Vec4f(0.f, 0.f, 0.f, 1.f);
            uniforms.mMaterialParams = osg::Vec4f(1.f, 0.f, 0.f, 0.f);
        }
        uniforms.mMaterialParams.y() = state.mPoint.mValue != nullptr ? state.mPoint.mValue->getSize() : 1.f;
        // Transparency and actor fading, as objects.frag applies them
        float alpha = 1.f;
        float actorFade = 1.f;
        if (state.mAlpha.mValue != nullptr)
            state.mAlpha.mValue->get(alpha);
        if (state.mActorFade.mValue != nullptr)
            state.mActorFade.mValue->get(actorFade);
        uniforms.mMaterialParams.z()
            = kind == ShaderKind::Lit || kind == ShaderKind::ShadowCast ? alpha * actorFade : 1.f;
        if (state.mSunSpecular.mValue != nullptr)
            state.mSunSpecular.mValue->get(uniforms.mSunSpecular);

        if (kind == ShaderKind::Sky)
        {
            float opacity = 1.f;
            if (state.mSkyOpacity.mValue != nullptr)
                state.mSkyOpacity.mValue->get(opacity);
            if (state.mSkyColor.mValue != nullptr)
                state.mSkyColor.mValue->get(uniforms.mSkyColor);
            if (state.mMoonBlend.mValue != nullptr)
                state.mMoonBlend.mValue->get(uniforms.mMoonBlend);
            if (state.mAtmosphereFade.mValue != nullptr)
                state.mAtmosphereFade.mValue->get(uniforms.mAtmosphereFade);
            uniforms.mSkyParams = osg::Vec4f(static_cast<float>(skyPass), opacity, 0.f, 0.f);
        }

        if (const osg::AlphaFunc* alphaFunc = state.mAlphaFunc.mValue)
        {
            // With shaders forced, the ShaderVisitor swaps the AlphaFunc for a Shader::RemovedAlphaFunc with a
            // default threshold and moves the real one into the alphaRef uniform.
            float reference = alphaFunc->getReferenceValue();
            if (state.mAlphaRef.mValue != nullptr)
                state.mAlphaRef.mValue->get(reference);
            uniforms.mAlphaTest
                = osg::Vec4f(reference, static_cast<float>(alphaFunc->getFunction() - GL_NEVER), 0.f, 0.f);
        }
        else
            uniforms.mAlphaTest = osg::Vec4f(0.f, static_cast<float>(GL_ALWAYS - GL_NEVER), 0.f, 0.f);

        osg::Texture* diffuseMap
            = binding.mDiffuseUnit >= 0 ? const_cast<osg::Texture*>(state.mTextures[diffuseUnit].mValue) : nullptr;
        id<MTLTexture> diffuseTexture = diffuseMap != nullptr ? context.mTextures.getTexture(*diffuseMap) : nil;
        osg::Texture* blendMap = usesBlendMap && binding.mBlendMapUnit >= 0
            ? const_cast<osg::Texture*>(state.mTextures[blendMapUnit].mValue)
            : nullptr;
        id<MTLTexture> blendTexture = blendMap != nullptr ? context.mTextures.getTexture(*blendMap) : nil;

        uniforms.mFlags[0] = static_cast<std::int32_t>(colorMode);
        uniforms.mFlags[2] = diffuseTexture != nil ? 1 : 0;
        uniforms.mFlags[3] = lit ? 1 : 0;
        uniforms.mFlags2[0] = blendTexture != nil && usesBlendMap ? 1 : 0;
        uniforms.mFlags2[1] = useDiffuseMapForShadowAlpha && diffuseTexture != nil ? 1 : 0;
        uniforms.mFlags2[2] = kind == ShaderKind::TerrainComposite ? 1 : 0;
        uniforms.mFlags2[3] = alphaTestShadows ? 1 : 0;
        if (kind != ShaderKind::Sky && state.mPortalExitPlane.mValue != nullptr)
            state.mPortalExitPlane.mValue->get(uniforms.mPortalExitPlane);
        if (state.mPortalBodyPlane.mValue != nullptr)
            state.mPortalBodyPlane.mValue->get(uniforms.mPortalBodyPlane);
        if (stageClip)
            uniforms.mPortalExitPlane = *context.mClipPlane;
        uniforms.mWaterClipPlane = context.mWaterClipPlane;

        context.setUniforms(&uniforms, sizeof(uniforms));

        if (clusters != nullptr)
        {
            ClusterUniforms clusterUniforms{};
            clusterUniforms.depthParams = simd_make_float4(clusters->mDepthParams.x(), clusters->mDepthParams.y(),
                clusters->mDepthParams.z(), clusters->mDepthParams.w());
            clusterUniforms.gridSize = simd_make_int4(sClusterGridX, sClusterGridY, sClusterGridZ, 0);
            context.setFragmentBytes(&clusterUniforms, sizeof(clusterUniforms), MetalLightBufferClusterUniforms);
            context.setFragmentBuffer(
                clusters->mLights.mBuffer, clusters->mLights.mOffset, MetalLightBufferPointLights);
            context.setFragmentBuffer(clusters->mGrid.mBuffer, clusters->mGrid.mOffset, MetalLightBufferGrid);
            context.setFragmentBuffer(clusters->mIndices.mBuffer, clusters->mIndices.mOffset, MetalLightBufferIndices);
        }

        context.setFragmentTexture(diffuseTexture != nil ? diffuseTexture : context.mTextures.getFallbackTexture(), 0);
        context.setFragmentSamplerState(
            diffuseTexture != nil ? context.mTextures.getSampler(*diffuseMap) : context.mTextures.getFallbackSampler(),
            0);
        context.setFragmentTexture(blendTexture != nil ? blendTexture : context.mTextures.getFallbackTexture(), 1);
        context.setFragmentSamplerState(
            blendTexture != nil ? context.mTextures.getSampler(*blendMap) : context.mTextures.getFallbackSampler(), 1);

        if (pipelineKey.mMaps != 0)
            bindMaterialMaps(state, binding, mapChannels, context);
        if (shadowCount > 0)
            bindShadows(state, shadowMaps, shadowCount, context);
        return true;
    }

    int SceneRenderer::getShadowMaps(const ResolvedState& state, DrawContext& context, ShadowMaps& shadowMaps)
    {
        int count = 0;
        for (std::size_t i = 0; i < sMaxShadowMaps; ++i)
        {
            int unit = -1;
            if (state.mShadowTextureUnits[i].mValue == nullptr || state.mShadowSpaceMatrices[i].mValue == nullptr
                || !state.mShadowTextureUnits[i].mValue->get(unit) || unit < 0
                || static_cast<std::size_t>(unit) >= sNumTextureUnits)
                break;
            // Disabled shadows bind a placeholder that compares as ALWAYS.
            osg::Texture* texture = const_cast<osg::Texture*>(state.mTextures[unit].mValue);
            if (texture == nullptr || !texture->getShadowComparison()
                || texture->getShadowCompareFunc() == osg::Texture::ALWAYS)
                break;
            // Only shadow maps already rendered this run have a depth render target.
            id<MTLTexture> metalTexture = context.mTextures.getTexture(*texture);
            if (metalTexture == nil || metalTexture.pixelFormat != MTLPixelFormatDepth32Float)
                break;
            shadowMaps[count++] = metalTexture;
        }
        return count;
    }

    void SceneRenderer::bindShadows(
        const ResolvedState& state, const ShadowMaps& shadowMaps, int count, DrawContext& context)
    {
        ShadowUniforms uniforms{};
        bool validRegions = true;
        for (int i = 0; i < count; ++i)
        {
            osg::Matrixf matrix;
            state.mShadowSpaceMatrices[i].mValue->get(matrix);
            std::memcpy(&uniforms.shadowSpace[i], matrix.ptr(), sizeof(uniforms.shadowSpace[i]));
            if (state.mValidRegionMatrices[i].mValue != nullptr)
            {
                state.mValidRegionMatrices[i].mValue->get(matrix);
                std::memcpy(&uniforms.validRegion[i], matrix.ptr(), sizeof(uniforms.validRegion[i]));
            }
            else
                validRegions = false;
        }
        float maximumDistance = std::numeric_limits<float>::max();
        float fadeStart = std::numeric_limits<float>::max();
        if (state.mMaximumShadowMapDistance.mValue != nullptr)
            state.mMaximumShadowMapDistance.mValue->get(maximumDistance);
        if (state.mShadowFadeStart.mValue != nullptr)
            state.mShadowFadeStart.mValue->get(fadeStart);
        uniforms.params = simd_make_float4(maximumDistance, fadeStart,
            Settings::shadows().mNormalOffsetDistance, validRegions ? 1.f : 0.f);
        context.setFragmentBytes(&uniforms, sizeof(uniforms), MetalShadowBuffer);

        for (std::size_t i = 0; i < sMaxShadowMaps; ++i)
            context.setFragmentTexture(
                static_cast<int>(i) < count ? shadowMaps[i] : mFallbackDepth, MetalTextureFirstShadowMap + i);
    }

    void SceneRenderer::bindWater(const ResolvedState& state, const osg::Matrixd& modelView,
        const osg::Matrixd& projection, DrawContext& context)
    {
        WaterUniforms uniforms{};
        const auto toSimd = [](const osg::Matrixf& matrix) {
            simd_float4x4 result;
            std::memcpy(&result, matrix.ptr(), sizeof(result));
            return result;
        };
        const auto toSimd4 = [](const osg::Vec4f& v) { return simd_make_float4(v.x(), v.y(), v.z(), v.w()); };
        uniforms.modelView = toSimd(osg::Matrixf(modelView));
        uniforms.modelViewProjection = toSimd(osg::Matrixf(modelView * reverseDepthProjection(projection)));

        osg::Vec3f nodePosition;
        if (state.mNodePosition.mValue != nullptr)
            state.mNodePosition.mValue->get(nodePosition);
        uniforms.nodePosition = simd_make_float4(
            nodePosition.x(), nodePosition.y(), nodePosition.z(), static_cast<float>(mSimulationTime));
        osg::Vec3f playerPosition;
        float rainIntensity = 0.f;
        if (state.mPlayerPosition.mValue != nullptr)
            state.mPlayerPosition.mValue->get(playerPosition);
        if (state.mRainIntensity.mValue != nullptr)
            state.mRainIntensity.mValue->get(rainIntensity);
        uniforms.playerPosition = simd_make_float4(playerPosition.x(), playerPosition.y(), playerPosition.z(), rainIntensity);

        // The shader works in the water's model space, as water.frag does with gl_ModelViewMatrixInverse.
        double fovy = 0, aspectRatio = 0, near = 1, far = 100000;
        if (context.mProjection != nullptr)
            context.mProjection->getPerspective(fovy, aspectRatio, near, far);
        const osg::Matrixd inverseModelView = osg::Matrixd::inverse(modelView);
        const osg::Vec3f camera = osg::Vec3d() * inverseModelView;
        uniforms.cameraPosition = simd_make_float4(camera.x(), camera.y(), camera.z(), static_cast<float>(near));
        osg::Vec4f sunPosition = mFrame.mSunDirection;
        if (state.mSunPosition.mValue != nullptr)
            state.mSunPosition.mValue->get(sunPosition);
        osg::Vec3f sunDirection = osg::Matrixd::transform3x3(
            osg::Vec3d(sunPosition.x(), sunPosition.y(), sunPosition.z()), inverseModelView);
        sunDirection.normalize();
        uniforms.sunDirection
            = simd_make_float4(sunDirection.x(), sunDirection.y(), sunDirection.z(), static_cast<float>(far));

        osg::Vec4f sunSpecular;
        osg::Vec4f sunAmbient = mFrame.mSunAmbient;
        if (state.mSunSpecular.mValue != nullptr)
            state.mSunSpecular.mValue->get(sunSpecular);
        if (state.mSunAmbient.mValue != nullptr)
            state.mSunAmbient.mValue->get(sunAmbient);
        uniforms.sunSpecular = toSimd4(sunSpecular);
        uniforms.sunAmbient = toSimd4(sunAmbient);
        uniforms.fogColor = toSimd4(mFrame.mFogColor);
        uniforms.fogRange = toSimd4(mFrame.mFogRange);

        const bool hasOpaque = context.mOpaqueColor != nil && context.mOpaqueDepth != nil;
        uniforms.rippleParams = simd_make_float4(static_cast<float>(SceneUtil::RippleSimulation::sTextureSize),
            SceneUtil::RippleSimulation::sWorldScale,
            hasOpaque ? static_cast<float>(context.mOpaqueColor.width) : 1.f,
            hasOpaque ? static_cast<float>(context.mOpaqueColor.height) : 1.f);
        uniforms.flags = simd_make_int4(hasOpaque ? 1 : 0, Settings::water().mSunlightScattering ? 1 : 0,
            Settings::water().mWobblyShores ? 1 : 0, std::clamp(Settings::water().mRainRippleDetail.get(), 0, 2));

        context.setUniforms(&uniforms, sizeof(uniforms));

        // The water state set has the normal map on unit 0, the reflection on unit 1 and the ripples on unit 4.
        const auto textureOf = [&](std::size_t unit) -> id<MTLTexture> {
            osg::Texture* texture = const_cast<osg::Texture*>(state.mTextures[unit].mValue);
            id<MTLTexture> result = texture != nullptr ? context.mTextures.getTexture(*texture) : nil;
            return result != nil ? result : context.mTextures.getFallbackTexture();
        };
        osg::Texture* normalMap = const_cast<osg::Texture*>(state.mTextures[0].mValue);
        context.setFragmentTexture(textureOf(0), MetalWaterTextureNormalMap);
        context.setFragmentSamplerState(
            normalMap != nullptr ? context.mTextures.getSampler(*normalMap) : context.mTextures.getFallbackSampler(),
            MetalWaterTextureNormalMap);
        context.setFragmentTexture(textureOf(1), MetalWaterTextureReflection);
        context.setFragmentTexture(textureOf(4), MetalWaterTextureRipples);
        context.setFragmentTexture(
            hasOpaque ? context.mOpaqueColor : context.mTextures.getFallbackTexture(), MetalWaterTextureOpaqueColor);
        context.setFragmentTexture(hasOpaque ? context.mOpaqueDepth : mFallbackDepth, MetalWaterTextureOpaqueDepth);
    }

    void SceneRenderer::bindMaterialMaps(const ResolvedState& state, const MaterialBinding& binding,
        const std::array<int, sNumMapSlots>& mapChannels, DrawContext& context)
    {
        const auto bindTexture = [&](int unit, NSUInteger index) {
            osg::Texture* texture = const_cast<osg::Texture*>(state.mTextures[unit].mValue);
            id<MTLTexture> metalTexture = texture != nullptr ? context.mTextures.getTexture(*texture) : nil;
            context.setFragmentTexture(
                metalTexture != nil ? metalTexture : context.mTextures.getFallbackTexture(), index);
            context.setFragmentSamplerState(
                metalTexture != nil ? context.mTextures.getSampler(*texture) : context.mTextures.getFallbackSampler(),
                index);
        };

        // Each map's texture matrix, reduced to its 2D affine part, and texture coordinate channel. OSG matrices
        // transform row vectors, so (u, v, 0, 1) * M gives u' = m00 u + m10 v + m30.
        MapUniforms maps{};
        bool anyCoordinates = false;
        for (std::size_t slot = 0; slot < sNumMapSlots; ++slot)
        {
            const int unit = binding.mMapUnits[slot];
            if (unit < 0)
                continue;
            anyCoordinates = true;
            bindTexture(unit, MetalTextureFirstMap + slot);
            osg::Matrixf matrix;
            if (const osg::Uniform* uniform = state.mTexMatrices[unit].mValue)
                uniform->get(matrix);
            maps.mTransforms[slot * 2]
                = osg::Vec4f(matrix(0, 0), matrix(1, 0), matrix(3, 0), static_cast<float>(mapChannels[slot]));
            maps.mTransforms[slot * 2 + 1] = osg::Vec4f(matrix(0, 1), matrix(1, 1), matrix(3, 1), 0.f);
        }
        if (anyCoordinates)
            context.setVertexBytes(&maps, sizeof(maps), MetalMaterialBufferMaps);

        if (binding.mEnvUnit >= 0)
        {
            bindTexture(binding.mEnvUnit, MetalTextureEnv);
            MaterialUniforms material{};
            material.mEnvMapColor = osg::Vec4f(1.f, 1.f, 1.f, 1.f);
            if (state.mEnvMapColor.mValue != nullptr)
                state.mEnvMapColor.mValue->get(material.mEnvMapColor);
            if (state.mBumpMapMatrix.mValue != nullptr)
            {
                osg::Matrix2 bump;
                state.mBumpMapMatrix.mValue->get(bump);
                // objects.frag computes bumpTex.rg * bumpMapMatrix, with OSG's rows as GLSL's columns.
                material.mBumpMapMatrix = osg::Vec4f(bump(0, 0), bump(0, 1), bump(1, 0), bump(1, 1));
            }
            if (state.mEnvMapLumaBias.mValue != nullptr)
            {
                osg::Vec2f lumaBias;
                state.mEnvMapLumaBias.mValue->get(lumaBias);
                material.mEnvMapLumaBias = osg::Vec4f(lumaBias.x(), lumaBias.y(), 0.f, 0.f);
            }
            context.setFragmentBytes(&material, sizeof(material), MetalMaterialBufferMaterial);
        }
    }

    void SceneRenderer::drawGeometry(const osg::Geometry& geometry, const ResolvedState& state,
        const osg::Matrixd& modelView, const osg::Matrixd& projection, DrawContext& context)
    {
        // A skinned mesh draws its unskinned source arrays, which the vertex function skins.
        const SceneUtil::RigGeometry::GpuSkinning* skinning = SceneUtil::RigGeometry::getGpuSkinning(geometry);
        const osg::Array* vertices = skinning != nullptr ? skinning->mPositions.get() : geometry.getVertexArray();
        if (vertices == nullptr || vertices->getNumElements() == 0
            || toVertexFormat(*vertices) != MTLVertexFormatFloat3)
            return;

        // Texture coordinate channels: the diffuse map's, then the blend map's or the second set, then any other sets
        // the material maps use. Maps beyond sMaxUVChannels distinct sets fall back to the first channel.
        const MaterialBinding& binding = state.mBinding;
        const osg::Array* firstTexCoords = geometry.getTexCoordArray(0);
        const auto texCoordsOf = [&](int unit) {
            const osg::Array* array = unit >= 0 ? geometry.getTexCoordArray(static_cast<unsigned>(unit)) : nullptr;
            return array != nullptr ? array : firstTexCoords;
        };
        std::array<const osg::Array*, sMaxUVChannels> channels{ texCoordsOf(std::max(binding.mDiffuseUnit, 0)) };
        channels[1] = texCoordsOf(binding.mBlendMapUnit >= 0 ? binding.mBlendMapUnit : 1);
        int numChannels = 2;
        std::array<int, sNumMapSlots> mapChannels{};
        for (std::size_t slot = 0; slot < sNumMapSlots; ++slot)
        {
            if (binding.mMapUnits[slot] < 0)
                continue;
            const osg::Array* array = texCoordsOf(binding.mMapUnits[slot]);
            const auto end = channels.begin() + numChannels;
            if (const auto found = std::find(channels.begin(), end, array); found != end)
                mapChannels[slot] = static_cast<int>(found - channels.begin());
            else if (numChannels < sMaxUVChannels)
            {
                channels[numChannels] = array;
                mapChannels[slot] = numChannels++;
            }
        }

        // Bind vertex attributes. Missing or per-primitive attributes read a single default value. Attributes the
        // shader variant does not read are left out of the pipeline.
        PipelineKey pipelineKey;
        pipelineKey.mMaps = binding.mMaps;
        pipelineKey.mUVChannels = numChannels;
        const unsigned vertexCount = vertices->getNumElements();
        const bool tangents = (binding.mMaps & MetalMapNormal) != 0;
        const osg::Array* normals = skinning != nullptr ? skinning->mNormals.get() : geometry.getNormalArray();
        const osg::Array* tangentArray = skinning != nullptr ? skinning->mTangents.get()
                                                             : geometry.getTexCoordArray(sTangentTexCoordSet);
        const osg::Array* arrays[sNumAttributes] = { vertices, normals, geometry.getColorArray(), channels[0],
            channels[1], channels[2], channels[3], tangents ? tangentArray : nullptr,
            skinning != nullptr ? skinning->mBoneIndices.get() : nullptr,
            skinning != nullptr ? skinning->mBoneWeights.get() : nullptr };
        const bool shadow = state.mKind == ShaderKind::ShadowCast;
        bool shadowAlpha = usesAlphaTest(state);
        if (shadow && state.mAlphaTestShadows.mValue != nullptr)
        {
            bool alphaTestShadows = false;
            state.mAlphaTestShadows.mValue->get(alphaTestShadows);
            shadowAlpha = shadowAlpha || alphaTestShadows;
        }
        const bool skinned = skinning != nullptr;
        const bool present[sNumAttributes] = { true, !shadow, !shadow || shadowAlpha, !shadow || shadowAlpha,
            !shadow, !shadow && numChannels > 2, !shadow && numChannels > 3, !shadow && tangents, skinned, skinned };
        const NSUInteger defaultOffsets[sNumAttributes] = { 0, sDefaultNormalOffset, sDefaultColorOffset,
            sDefaultTexCoordOffset, sDefaultTexCoordOffset, sDefaultTexCoordOffset, sDefaultTexCoordOffset,
            sDefaultTangentOffset, 0, 0 };
        const MTLVertexFormat defaultFormats[sNumAttributes] = { MTLVertexFormatFloat3, MTLVertexFormatFloat3,
            MTLVertexFormatFloat4, MTLVertexFormatFloat2, MTLVertexFormatFloat2, MTLVertexFormatFloat2,
            MTLVertexFormatFloat2, MTLVertexFormatFloat4, MTLVertexFormatInvalid, MTLVertexFormatInvalid };
        bool hasVertexColors = false;

        for (std::size_t i = 0; i < sNumAttributes; ++i)
        {
            if (!present[i])
                continue;
            const osg::Array* array = arrays[i];
            VertexAttributeKey& attribute = pipelineKey.mAttributes[i];
            const NSUInteger bufferIndex = sFirstVertexBuffer - i;

            const MTLVertexFormat format = array != nullptr ? toVertexFormat(*array) : MTLVertexFormatInvalid;
            const bool usable = format != MTLVertexFormatInvalid && array->getNumElements() > 0
                && array->getBinding() != osg::Array::BIND_OFF;
            if (!usable)
            {
                attribute = VertexAttributeKey{ defaultFormats[i], 16, true };
                context.setVertexBuffer(mDefaultAttributes, defaultOffsets[i], bufferIndex);
                continue;
            }

            const bool perVertex
                = array->getBinding() != osg::Array::BIND_OVERALL && array->getNumElements() >= vertexCount;
            attribute = VertexAttributeKey{ format, array->getElementSize(), !perVertex };
            const BufferRange range = mGeometry->getBuffer(*array, context.mAllocator);
            if (range.mBuffer == nil)
                return;
            context.setVertexBuffer(range.mBuffer, range.mOffset, bufferIndex);

            if (i == sColorAttribute)
                hasVertexColors = true;
        }

        for (unsigned i = 0; i < geometry.getNumPrimitiveSets(); ++i)
            if (geometry.getPrimitiveSet(i)->getMode() == GL_POINTS)
                pipelineKey.mPoints = true;

        if (skinned)
        {
            if (skinning->mPalette.empty() || pipelineKey.mAttributes[sBoneIndicesAttribute].mConstant
                || pipelineKey.mAttributes[sBoneWeightsAttribute].mConstant)
                return;
            pipelineKey.mSkinned = true;
        }

        if (!prepareDraw(state, binding, mapChannels, pipelineKey, hasVertexColors, modelView, projection, context))
            return;

        if (skinned)
        {
            const std::size_t size = skinning->mPalette.size() * sizeof(osg::Matrixf);
            const FrameAllocator::Allocation allocation = context.mAllocator.allocate(size);
            std::memcpy(allocation.mData, skinning->mPalette.data(), size);
            context.setVertexBuffer(allocation.mBuffer, allocation.mOffset, MetalSkinningBuffer);
        }

        for (unsigned i = 0; i < geometry.getNumPrimitiveSets(); ++i)
        {
            const osg::PrimitiveSet* primitiveSet = geometry.getPrimitiveSet(i);
            const GLenum mode = primitiveSet->getMode();

            MTLPrimitiveType primitiveType;
            bool convert = false;
            switch (mode)
            {
                case GL_TRIANGLES:
                    primitiveType = MTLPrimitiveTypeTriangle;
                    break;
                case GL_TRIANGLE_STRIP:
                    primitiveType = MTLPrimitiveTypeTriangleStrip;
                    break;
                case GL_LINES:
                    primitiveType = MTLPrimitiveTypeLine;
                    break;
                case GL_LINE_STRIP:
                    primitiveType = MTLPrimitiveTypeLineStrip;
                    break;
                case GL_POINTS:
                    primitiveType = MTLPrimitiveTypePoint;
                    break;
                case GL_LINE_LOOP:
                    primitiveType = MTLPrimitiveTypeLine;
                    convert = true;
                    break;
                case GL_TRIANGLE_FAN:
                case GL_QUADS:
                case GL_QUAD_STRIP:
                case GL_POLYGON:
                    primitiveType = MTLPrimitiveTypeTriangle;
                    convert = true;
                    break;
                default:
                    continue;
            }

            if (convert)
            {
                const ConvertedIndices indices = mGeometry->getConvertedIndices(*primitiveSet);
                if (indices.mCount > 0 && indices.mRange.mBuffer != nil)
                    context.drawIndexedPrimitives(primitiveType, indices.mCount, MTLIndexTypeUInt32, indices.mRange);
                continue;
            }

            switch (primitiveSet->getType())
            {
                case osg::PrimitiveSet::DrawArraysPrimitiveType:
                {
                    const auto& drawArrays = static_cast<const osg::DrawArrays&>(*primitiveSet);
                    if (drawArrays.getCount() > 0)
                        context.drawPrimitives(primitiveType, static_cast<NSUInteger>(drawArrays.getFirst()),
                            static_cast<NSUInteger>(drawArrays.getCount()));
                    break;
                }
                case osg::PrimitiveSet::DrawArrayLengthsPrimitiveType:
                {
                    const auto& lengths = static_cast<const osg::DrawArrayLengths&>(*primitiveSet);
                    NSUInteger first = static_cast<NSUInteger>(lengths.getFirst());
                    for (const GLsizei length : lengths)
                    {
                        if (length > 0)
                            context.drawPrimitives(primitiveType, first, static_cast<NSUInteger>(length));
                        first += static_cast<NSUInteger>(length);
                    }
                    break;
                }
                case osg::PrimitiveSet::DrawElementsUBytePrimitiveType:
                case osg::PrimitiveSet::DrawElementsUShortPrimitiveType:
                case osg::PrimitiveSet::DrawElementsUIntPrimitiveType:
                {
                    const NSUInteger count = primitiveSet->getNumIndices();
                    if (count == 0)
                        break;
                    const BufferRange range = mGeometry->getIndexBuffer(*primitiveSet, context.mAllocator);
                    if (range.mBuffer == nil)
                        break;
                    const MTLIndexType indexType
                        = primitiveSet->getType() == osg::PrimitiveSet::DrawElementsUIntPrimitiveType
                        ? MTLIndexTypeUInt32
                        : MTLIndexTypeUInt16;
                    context.drawIndexedPrimitives(primitiveType, count, indexType, range);
                    break;
                }
                default:
                    break;
            }
        }
    }

    void SceneRenderer::drawParticles(const osgParticle::ParticleSystem& particles, const ResolvedState& state,
        const osg::Matrixd& modelView, const osg::Matrixd& projection, DrawContext& context)
    {
        osgParticle::ParticleSystem::ScopedReadLock lock(*particles.getReadWriteMutex());

        const int numParticles = particles.numParticles();
        if (numParticles == 0 || particles.areAllParticlesDead())
            return;

        // Quad axes in the particle system's space, as osgParticle::ParticleSystem computes them.
        osg::Vec3 xAxis = particles.getAlignVectorX();
        osg::Vec3 yAxis = particles.getAlignVectorY();
        if (particles.getParticleAlignment() == osgParticle::ParticleSystem::BILLBOARD)
        {
            xAxis = osg::Matrixd::transform3x3(modelView, xAxis);
            yAxis = osg::Matrixd::transform3x3(modelView, yAxis);
            xAxis.normalize();
            yAxis.normalize();
        }

        const FrameAllocator::Allocation allocation
            = context.mAllocator.allocate(static_cast<std::size_t>(numParticles) * 6 * sizeof(ParticleVertex));
        auto* vertices = static_cast<ParticleVertex*>(allocation.mData);
        NSUInteger vertexCount = 0;

        for (int i = 0; i < numParticles; ++i)
        {
            const osgParticle::Particle* particle = particles.getParticle(i);
            if (!particle->isAlive())
                continue;

            osg::Vec3 particleX = xAxis;
            osg::Vec3 particleY = yAxis;
            const osg::Vec3& angle = particle->getAngle();
            if (angle.x() != 0.f || angle.y() != 0.f || angle.z() != 0.f)
            {
                osg::Matrix rotation;
                rotation.makeRotate(angle.x(), xAxis, angle.y(), yAxis, angle.z(), xAxis ^ yAxis);
                particleX = osg::Matrixd::transform3x3(xAxis, rotation);
                particleY = osg::Matrixd::transform3x3(yAxis, rotation);
            }

            const float halfSize = particle->getCurrentSize() * 0.5f;
            const osg::Vec3 halfX = particleX * halfSize;
            const osg::Vec3 halfY = particleY * halfSize;
            const osg::Vec3& center = particle->getPosition();

            const osg::Vec4& color = particle->getCurrentColor();
            const float alpha = color.a() * particle->getCurrentAlpha();
            const float s = particle->getSTexCoord();
            const float t = particle->getTTexCoord();
            const float sTile = particle->getSTexTile();
            const float tTile = particle->getTTexTile();

            const auto corner = [&](const osg::Vec3& position, float u, float v) {
                ParticleVertex& vertex = vertices[vertexCount++];
                vertex.mPosition[0] = position.x();
                vertex.mPosition[1] = position.y();
                vertex.mPosition[2] = position.z();
                vertex.mColor[0] = color.r();
                vertex.mColor[1] = color.g();
                vertex.mColor[2] = color.b();
                vertex.mColor[3] = alpha;
                vertex.mTexCoord[0] = u;
                vertex.mTexCoord[1] = v;
            };

            corner(center - halfX - halfY, s, t);
            corner(center + halfX - halfY, s + sTile, t);
            corner(center + halfX + halfY, s + sTile, t + tTile);
            corner(center - halfX - halfY, s, t);
            corner(center + halfX + halfY, s + sTile, t + tTile);
            corner(center - halfX + halfY, s, t + tTile);
        }

        if (vertexCount == 0)
            return;

        PipelineKey pipelineKey;
        pipelineKey.mAttributes[sPositionAttribute] = VertexAttributeKey{ MTLVertexFormatFloat3, 36, false };
        pipelineKey.mAttributes[sNormalAttribute] = VertexAttributeKey{ MTLVertexFormatFloat3, 16, true };
        pipelineKey.mAttributes[sColorAttribute] = VertexAttributeKey{ MTLVertexFormatFloat4, 36, false };
        pipelineKey.mAttributes[sTexCoordAttribute] = VertexAttributeKey{ MTLVertexFormatFloat2, 36, false };
        pipelineKey.mAttributes[sTexCoord1Attribute] = VertexAttributeKey{ MTLVertexFormatFloat2, 36, false };

        context.setVertexBuffer(allocation.mBuffer, allocation.mOffset + offsetof(ParticleVertex, mPosition),
            sFirstVertexBuffer - sPositionAttribute);
        context.setVertexBuffer(mDefaultAttributes, sDefaultNormalOffset, sFirstVertexBuffer - sNormalAttribute);
        context.setVertexBuffer(allocation.mBuffer, allocation.mOffset + offsetof(ParticleVertex, mColor),
            sFirstVertexBuffer - sColorAttribute);
        context.setVertexBuffer(allocation.mBuffer, allocation.mOffset + offsetof(ParticleVertex, mTexCoord),
            sFirstVertexBuffer - sTexCoordAttribute);
        context.setVertexBuffer(allocation.mBuffer, allocation.mOffset + offsetof(ParticleVertex, mTexCoord),
            sFirstVertexBuffer - sTexCoord1Attribute);

        // Particles draw with their diffuse texture only.
        MaterialBinding binding;
        binding.mDiffuseUnit = std::max(state.mBinding.mDiffuseUnit, 0);
        binding.mBlendMapUnit = state.mBinding.mBlendMapUnit;
        if (!prepareDraw(state, binding, {}, pipelineKey, true, modelView, projection, context))
            return;

        context.drawPrimitives(MTLPrimitiveTypeTriangle, 0, vertexCount);
    }
}
