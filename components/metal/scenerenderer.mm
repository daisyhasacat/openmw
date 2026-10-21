#include "scenerenderer.hpp"

#include <cstring>
#include <stdexcept>
#include <string_view>

#include <osg/AlphaFunc>
#include <osg/BlendFunc>
#include <osg/ColorMask>
#include <osg/CullFace>
#include <osg/Depth>
#include <osg/Geometry>
#include <osg/Program>
#include <osg/Texture>

#include <osgUtil/CullVisitor>
#include <osgUtil/RenderStage>
#include <osgUtil/StateGraph>

#include <osgViewer/Viewer>

#include <components/sceneutil/material.hpp>

#include "blendfactor.hpp"
#include "frameallocator.hpp"
#include "geometrycache.hpp"
#include "sceneenvironment.hpp"
#include "shaderlibrary.hpp"
#include "texturecache.hpp"

namespace Metal
{
    namespace
    {
        // Attribute locations in world.vert: position, normal, color, texture coordinates.
        constexpr std::size_t sColorAttribute = 2;
        constexpr std::size_t sNumAttributes = 4;

        // Vertex attribute i is read from buffer index sFirstVertexBuffer - i, above the indices SPIRV-Cross assigns
        // to shader resources.
        constexpr NSUInteger sFirstVertexBuffer = 30;

        // Offsets of the values used for missing attributes in mDefaultAttributes.
        constexpr NSUInteger sDefaultNormalOffset = 0;
        constexpr NSUInteger sDefaultColorOffset = 16;
        constexpr NSUInteger sDefaultTexCoordOffset = 32;

        // Must match DrawUniforms in files/shaders/metal/world.vert and world.frag.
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
            osg::Vec4f mSunDirection;
            osg::Vec4f mSunDiffuse;
            osg::Vec4f mSunAmbient;
            osg::Vec4f mFogColor;
            osg::Vec4f mFogRange;
            osg::Vec4f mAlphaTest;
            osg::Vec4f mSkyColor;
            osg::Vec4f mSkyParams;
            osg::Vec4f mMoonBlend;
            osg::Vec4f mAtmosphereFade;
            std::int32_t mFlags[4];
            std::int32_t mFlags2[4];
        };
        static_assert(sizeof(osg::Matrixf) == 64);
        static_assert(sizeof(DrawUniforms) == 4 * 64 + 14 * 16 + 2 * 16);

        // From files/shaders/lib/sky/passes.glsl
        constexpr int sSunflashQueryPass = 5;

        // Placeholder until the water shader is ported.
        const osg::Vec4f sWaterColor(0.12f, 0.25f, 0.32f, 0.75f);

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

        MTLCompareFunction toCompareFunction(unsigned function)
        {
            switch (function)
            {
                case GL_NEVER:
                    return MTLCompareFunctionNever;
                case GL_LESS:
                    return MTLCompareFunctionLess;
                case GL_EQUAL:
                    return MTLCompareFunctionEqual;
                case GL_LEQUAL:
                    return MTLCompareFunctionLessEqual;
                case GL_GREATER:
                    return MTLCompareFunctionGreater;
                case GL_NOTEQUAL:
                    return MTLCompareFunctionNotEqual;
                case GL_GEQUAL:
                    return MTLCompareFunctionGreaterEqual;
                default:
                    return MTLCompareFunctionAlways;
            }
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
        DrawUniforms mFrameUniforms;
        id<MTLRenderPipelineState> mBoundPipeline = nil;
        id<MTLDepthStencilState> mBoundDepthState = nil;
        MTLCullMode mBoundCullMode = MTLCullModeNone;
        unsigned mDrawCalls = 0;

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

    SceneRenderer::SceneRenderer(id<MTLDevice> device, MTLPixelFormat colorFormat, MTLPixelFormat depthFormat,
        const std::filesystem::path& shaderPath)
        : mDevice(device)
        , mColorFormat(colorFormat)
        , mDepthFormat(depthFormat)
        , mVertexFunction(compileShaderFunction(device, shaderPath / "metal" / "world.vert"))
        , mFragmentFunction(compileShaderFunction(device, shaderPath / "metal" / "world.frag"))
        , mCullVisitor(new osgUtil::CullVisitor)
        , mStateGraph(new osgUtil::StateGraph)
        , mRenderStage(new osgUtil::RenderStage)
        , mGeometry(std::make_unique<GeometryCache>(device))
    {
        const float defaults[12] = { 0.f, 0.f, 1.f, 0.f, 1.f, 1.f, 1.f, 1.f, 0.f, 0.f, 0.f, 0.f };
        mDefaultAttributes = [mDevice newBufferWithBytes:defaults
                                                  length:sizeof(defaults)
                                                 options:MTLResourceStorageModeShared];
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
    }

    unsigned SceneRenderer::draw(id<MTLRenderCommandEncoder> encoder, FrameAllocator& allocator,
        TextureCache& textures, const SceneEnvironment& environment, const osg::Matrixd& viewMatrix,
        unsigned frameNumber)
    {
        mGeometry->beginFrame(frameNumber);
        mResolvedStates.clear();

        DrawContext context{ encoder, allocator, textures, {} };
        DrawUniforms& frame = context.mFrameUniforms;

        osg::Vec3f sunDirection(environment.mSunPosition.x(), environment.mSunPosition.y(),
            environment.mSunPosition.z());
        sunDirection = osg::Matrixd::transform3x3(sunDirection, viewMatrix);
        sunDirection.normalize();
        frame.mSunDirection = osg::Vec4f(sunDirection, 0.f);
        frame.mSunDiffuse = environment.mSunDiffuse;
        frame.mSunAmbient = environment.mSunAmbient;
        frame.mFogColor = environment.mFogColor;
        frame.mFogRange = osg::Vec4f(environment.mFogStart, environment.mFogEnd, 0.f, 0.f);

        [encoder pushDebugGroup:@"Scene"];
        [encoder setFrontFacingWinding:MTLWindingCounterClockwise];
        [encoder setCullMode:MTLCullModeNone];

        drawBin(*mRenderStage, context);

        [encoder popDebugGroup];

        mGeometry->collectGarbage();

        return context.mDrawCalls;
    }

    void SceneRenderer::drawBin(const osgUtil::RenderBin& bin, DrawContext& context)
    {
        // Same order as osgUtil::RenderBin::draw: negative bins, then this bin's leaves, then the rest.
        for (const auto& [number, child] : bin.getRenderBinList())
            if (number < 0)
                drawBin(*child, context);

        for (const osgUtil::RenderLeaf* leaf : bin.getRenderLeafList())
            drawLeaf(*leaf, context);

        for (const osgUtil::StateGraph* graph : bin.getStateGraphList())
            for (const osg::ref_ptr<osgUtil::RenderLeaf>& leaf : graph->_leaves)
                drawLeaf(*leaf, context);

        for (const auto& [number, child] : bin.getRenderBinList())
            if (number >= 0)
                drawBin(*child, context);
    }

    const SceneRenderer::ResolvedState& SceneRenderer::resolve(const osgUtil::StateGraph& graph)
    {
        const auto found = mResolvedStates.find(&graph);
        if (found != mResolvedStates.end())
            return found->second;

        ResolvedState state = graph._parent != nullptr ? resolve(*graph._parent) : ResolvedState{};

        if (const osg::StateSet* stateSet = graph.getStateSet())
        {
            for (const auto& [key, value] : stateSet->getAttributeList())
            {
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
                    default:
                        break;
                }
            }

            for (const auto& [mode, value] : stateSet->getModeList())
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
                    default:
                        break;
                }
            }

            const osg::StateSet::TextureAttributeList& textures = stateSet->getTextureAttributeList();
            for (std::size_t unit = 0; unit < std::min<std::size_t>(textures.size(), 2); ++unit)
            {
                const auto texture = textures[unit].find(osg::StateAttribute::TypeMemberPair(osg::StateAttribute::TEXTURE, 0));
                if (texture == textures[unit].end())
                    continue;
                applyAttribute<osg::Texture>(unit == 0 ? state.mDiffuseMap : state.mBlendMap,
                    texture->second.first.get(), texture->second.second);
            }

            for (const auto& [name, value] : stateSet->getUniformList())
            {
                if (name == "texMat0")
                    applyAttribute<osg::Uniform>(state.mDiffuseTexMatrix, value.first.get(), value.second);
                else if (name == "texMat1")
                    applyAttribute<osg::Uniform>(state.mBlendMapTexMatrix, value.first.get(), value.second);
                else if (name == "pass")
                    applyAttribute<osg::Uniform>(state.mSkyPass, value.first.get(), value.second);
                else if (name == "diffuseColor")
                    applyAttribute<osg::Uniform>(state.mSkyColor, value.first.get(), value.second);
                else if (name == "opacity")
                    applyAttribute<osg::Uniform>(state.mSkyOpacity, value.first.get(), value.second);
                else if (name == "moonBlend")
                    applyAttribute<osg::Uniform>(state.mMoonBlend, value.first.get(), value.second);
                else if (name == "atmosphereFade")
                    applyAttribute<osg::Uniform>(state.mAtmosphereFade, value.first.get(), value.second);
            }
        }

        return mResolvedStates.emplace(&graph, state).first->second;
    }

    SceneRenderer::ShaderKind SceneRenderer::getShaderKind(const osg::Program* program)
    {
        if (program == nullptr)
            return ShaderKind::Lit;

        const auto found = mShaderKinds.find(program);
        if (found != mShaderKinds.end())
            return found->second;

        // ShaderManager names shaders "<counter> <template name>".
        ShaderKind kind = ShaderKind::Lit;
        for (unsigned i = 0; i < program->getNumShaders(); ++i)
        {
            const std::string_view name = program->getShader(i)->getName();
            if (name.find("water") != std::string_view::npos)
                kind = ShaderKind::Water;
            else if (name.find("sky") != std::string_view::npos)
                kind = ShaderKind::Sky;
            else if (name.find("nolighting") != std::string_view::npos || name.find("debug") != std::string_view::npos)
                kind = ShaderKind::Unlit;
        }

        mShaderKinds.emplace(program, kind);
        return kind;
    }

    id<MTLRenderPipelineState> SceneRenderer::getPipeline(const PipelineKey& key)
    {
        const auto found = mPipelines.find(key);
        if (found != mPipelines.end())
            return found->second;

        MTLVertexDescriptor* vertexDescriptor = [MTLVertexDescriptor vertexDescriptor];
        for (std::size_t i = 0; i < sNumAttributes; ++i)
        {
            const VertexAttributeKey& attribute = key.mAttributes[i];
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
        descriptor.vertexFunction = mVertexFunction;
        descriptor.fragmentFunction = mFragmentFunction;
        descriptor.vertexDescriptor = vertexDescriptor;
        descriptor.depthAttachmentPixelFormat = mDepthFormat;

        MTLRenderPipelineColorAttachmentDescriptor* color = descriptor.colorAttachments[0];
        color.pixelFormat = mColorFormat;
        color.writeMask = static_cast<MTLColorWriteMask>(key.mColorMask);
        color.blendingEnabled = key.mBlend;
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

    void SceneRenderer::drawLeaf(const osgUtil::RenderLeaf& leaf, DrawContext& context)
    {
        const osg::Geometry* geometry = leaf.getDrawable() != nullptr ? leaf.getDrawable()->asGeometry() : nullptr;
        if (geometry == nullptr || leaf._parent == nullptr || !leaf._modelview || !leaf._projection)
            return;

        const osg::Array* vertices = geometry->getVertexArray();
        if (vertices == nullptr || vertices->getNumElements() == 0 || toVertexFormat(*vertices) != MTLVertexFormatFloat3)
            return;

        const ResolvedState& state = resolve(*leaf._parent);
        const ShaderKind kind = getShaderKind(state.mProgram.mValue);

        PipelineKey pipelineKey;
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

        // Bind vertex attributes. Missing or per-primitive attributes read a single default value.
        const unsigned vertexCount = vertices->getNumElements();
        const osg::Array* arrays[sNumAttributes] = { vertices, geometry->getNormalArray(), geometry->getColorArray(),
            geometry->getTexCoordArray(0) };
        const NSUInteger defaultOffsets[sNumAttributes] = { 0, sDefaultNormalOffset, sDefaultColorOffset,
            sDefaultTexCoordOffset };
        const MTLVertexFormat defaultFormats[sNumAttributes]
            = { MTLVertexFormatFloat3, MTLVertexFormatFloat3, MTLVertexFormatFloat4, MTLVertexFormatFloat2 };
        bool hasVertexColors = false;

        for (std::size_t i = 0; i < sNumAttributes; ++i)
        {
            const osg::Array* array = arrays[i];
            VertexAttributeKey& attribute = pipelineKey.mAttributes[i];
            const NSUInteger bufferIndex = sFirstVertexBuffer - i;

            const MTLVertexFormat format = array != nullptr ? toVertexFormat(*array) : MTLVertexFormatInvalid;
            const bool usable = format != MTLVertexFormatInvalid && array->getNumElements() > 0
                && array->getBinding() != osg::Array::BIND_OFF;
            if (!usable)
            {
                attribute = VertexAttributeKey{ defaultFormats[i], 16, true };
                [context.mEncoder setVertexBuffer:mDefaultAttributes offset:defaultOffsets[i] atIndex:bufferIndex];
                continue;
            }

            const bool perVertex
                = array->getBinding() != osg::Array::BIND_OVERALL && array->getNumElements() >= vertexCount;
            attribute = VertexAttributeKey{ format, array->getElementSize(), !perVertex };
            const BufferRange range = mGeometry->getBuffer(*array, context.mAllocator);
            if (range.mBuffer == nil)
                return;
            [context.mEncoder setVertexBuffer:range.mBuffer offset:range.mOffset atIndex:bufferIndex];

            if (i == sColorAttribute)
                hasVertexColors = true;
        }

        id<MTLRenderPipelineState> pipeline = getPipeline(pipelineKey);
        if (pipeline != context.mBoundPipeline)
        {
            [context.mEncoder setRenderPipelineState:pipeline];
            context.mBoundPipeline = pipeline;
        }

        // Disabling the depth test also disables depth writes, as in OpenGL.
        const bool depthTest = state.mDepthTest.mEnabled;
        const unsigned depthFunction
            = !depthTest ? GL_ALWAYS : (state.mDepth.mValue ? state.mDepth.mValue->getFunction() : GL_LESS);
        const bool depthWrite = depthTest && (state.mDepth.mValue ? state.mDepth.mValue->getWriteMask() : true);
        id<MTLDepthStencilState> depthState = getDepthState(depthFunction, depthWrite);
        if (depthState != context.mBoundDepthState)
        {
            [context.mEncoder setDepthStencilState:depthState];
            context.mBoundDepthState = depthState;
        }

        MTLCullMode cullMode = MTLCullModeNone;
        if (state.mCullFaceMode.mEnabled)
        {
            const osg::CullFace::Mode mode
                = state.mCullFace.mValue ? state.mCullFace.mValue->getMode() : osg::CullFace::BACK;
            if (mode == osg::CullFace::FRONT_AND_BACK)
                return;
            cullMode = mode == osg::CullFace::FRONT ? MTLCullModeFront : MTLCullModeBack;
        }
        if (cullMode != context.mBoundCullMode)
        {
            [context.mEncoder setCullMode:cullMode];
            context.mBoundCullMode = cullMode;
        }

        // Per-draw uniforms
        DrawUniforms uniforms = context.mFrameUniforms;
        const osg::Matrixd& modelView = *leaf._modelview;
        uniforms.mModelView = modelView;
        uniforms.mModelViewProjection = modelView * *leaf._projection;
        if (state.mDiffuseTexMatrix.mValue != nullptr)
            state.mDiffuseTexMatrix.mValue->get(uniforms.mDiffuseTexMatrix);
        if (state.mBlendMapTexMatrix.mValue != nullptr)
            state.mBlendMapTexMatrix.mValue->get(uniforms.mBlendMapTexMatrix);

        const bool lit = kind == ShaderKind::Lit;
        // Vertex colors only take part through the material's color mode. Without a material, they are the color.
        SceneUtil::VertexColorModes colorMode
            = hasVertexColors ? SceneUtil::VertexColorModes::AmbientAndDiffuse : SceneUtil::VertexColorModes::None;
        if (const SceneUtil::Material* material = state.mMaterial.mValue)
        {
            uniforms.mMaterialDiffuse = material->getDiffuse();
            uniforms.mMaterialAmbient = material->getAmbient();
            uniforms.mMaterialEmission = material->getEmission();
            uniforms.mMaterialParams = osg::Vec4f(material->getEmissiveMultiplier(), 0.f, 0.f, 0.f);
            colorMode = hasVertexColors ? material->getVertexColorMode() : SceneUtil::VertexColorModes::None;
        }
        else
        {
            uniforms.mMaterialDiffuse = osg::Vec4f(1.f, 1.f, 1.f, 1.f);
            uniforms.mMaterialAmbient = osg::Vec4f(1.f, 1.f, 1.f, 1.f);
            uniforms.mMaterialEmission = osg::Vec4f(0.f, 0.f, 0.f, 1.f);
            uniforms.mMaterialParams = osg::Vec4f(1.f, 0.f, 0.f, 0.f);
        }

        if (kind == ShaderKind::Sky)
        {
            int pass = 0;
            float opacity = 1.f;
            if (state.mSkyPass.mValue != nullptr)
                state.mSkyPass.mValue->get(pass);
            if (pass == sSunflashQueryPass)
                return;
            if (state.mSkyOpacity.mValue != nullptr)
                state.mSkyOpacity.mValue->get(opacity);
            if (state.mSkyColor.mValue != nullptr)
                state.mSkyColor.mValue->get(uniforms.mSkyColor);
            if (state.mMoonBlend.mValue != nullptr)
                state.mMoonBlend.mValue->get(uniforms.mMoonBlend);
            if (state.mAtmosphereFade.mValue != nullptr)
                state.mAtmosphereFade.mValue->get(uniforms.mAtmosphereFade);
            uniforms.mSkyParams = osg::Vec4f(static_cast<float>(pass), opacity, 0.f, 0.f);
        }

        if (const osg::AlphaFunc* alphaFunc = state.mAlphaFunc.mValue)
            uniforms.mAlphaTest = osg::Vec4f(alphaFunc->getReferenceValue(),
                static_cast<float>(alphaFunc->getFunction() - GL_NEVER), 0.f, 0.f);
        else
            uniforms.mAlphaTest = osg::Vec4f(0.f, static_cast<float>(GL_ALWAYS - GL_NEVER), 0.f, 0.f);

        osg::Texture* diffuseMap = const_cast<osg::Texture*>(state.mDiffuseMap.mValue);
        id<MTLTexture> diffuseTexture = diffuseMap != nullptr ? context.mTextures.getTexture(*diffuseMap) : nil;
        osg::Texture* blendMap = const_cast<osg::Texture*>(state.mBlendMap.mValue);
        id<MTLTexture> blendTexture = blendMap != nullptr ? context.mTextures.getTexture(*blendMap) : nil;

        uniforms.mFlags[0] = static_cast<std::int32_t>(colorMode);
        uniforms.mFlags[1] = lit ? 1 : 0;
        uniforms.mFlags[2] = diffuseTexture != nil ? 1 : 0;
        uniforms.mFlags[3] = kind == ShaderKind::Lit || kind == ShaderKind::Water ? 1 : 0;
        uniforms.mFlags2[0] = blendTexture != nil && kind != ShaderKind::Sky ? 1 : 0;
        uniforms.mFlags2[1] = kind == ShaderKind::Sky ? 1 : 0;

        if (kind == ShaderKind::Water)
        {
            uniforms.mMaterialDiffuse = sWaterColor;
            uniforms.mFlags[0] = 0;
            uniforms.mFlags[2] = 0;
        }

        [context.mEncoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:0];
        [context.mEncoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];

        [context.mEncoder setFragmentTexture:diffuseTexture != nil ? diffuseTexture : context.mTextures.getFallbackTexture()
                                     atIndex:0];
        [context.mEncoder setFragmentSamplerState:diffuseTexture != nil ? context.mTextures.getSampler(*diffuseMap)
                                                                        : context.mTextures.getFallbackSampler()
                                          atIndex:0];
        [context.mEncoder setFragmentTexture:blendTexture != nil ? blendTexture : context.mTextures.getFallbackTexture()
                                     atIndex:1];
        [context.mEncoder setFragmentSamplerState:blendTexture != nil ? context.mTextures.getSampler(*blendMap)
                                                                      : context.mTextures.getFallbackSampler()
                                          atIndex:1];

        for (unsigned i = 0; i < geometry->getNumPrimitiveSets(); ++i)
        {
            const osg::PrimitiveSet* primitiveSet = geometry->getPrimitiveSet(i);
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
                case GL_TRIANGLE_FAN:
                case GL_QUADS:
                case GL_QUAD_STRIP:
                case GL_POLYGON:
                    primitiveType = MTLPrimitiveTypeTriangle;
                    convert = true;
                    break;
                default:
                    // Points need a point size the shader does not write yet, and line loops have no Metal equivalent.
                    continue;
            }

            if (convert)
            {
                const ConvertedIndices indices = mGeometry->getTriangleList(*primitiveSet);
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
}
