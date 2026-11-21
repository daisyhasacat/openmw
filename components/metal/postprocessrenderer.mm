#include "postprocessrenderer.hpp"

#include <algorithm>
#include <array>
#include <cstring>
#include <map>
#include <set>
#include <string>
#include <tuple>
#include <vector>

#include <osg/BlendEquation>
#include <osg/BlendFunc>
#include <osg/Program>
#include <osg/StateSet>
#include <osg/Texture2D>
#include <osg/Uniform>

#include <components/debug/debuglog.hpp>
#include <components/fx/canvas.hpp>
#include <components/fx/stateupdater.hpp>
#include <components/sceneutil/color.hpp>
#include <components/settings/values.hpp>
#include <components/shadercross/shadercross.hpp>

#include <shaderinterface.h>

#include "blendfactor.hpp"
#include "shaderlibrary.hpp"
#include "texturecache.hpp"

namespace Metal
{
    namespace
    {
        // The fullscreen triangle's vertex buffer index, clear of the translated shaders' buffers
        constexpr NSUInteger sVertexBuffer = 30;
        constexpr MTLPixelFormat sDepthFormat = MTLPixelFormatR32Float;
        constexpr MTLPixelFormat sLuminanceFormat = MTLPixelFormatR16Float;

        MTLPixelFormat toPixelFormat(GLint internalFormat)
        {
            switch (internalFormat)
            {
                case GL_RED:
                case GL_R8:
                    return MTLPixelFormatR8Unorm;
                case GL_R16F:
                    return MTLPixelFormatR16Float;
                case GL_R32F:
                case GL_DEPTH_COMPONENT16:
                case GL_DEPTH_COMPONENT24:
                case GL_DEPTH_COMPONENT32:
                case GL_DEPTH_COMPONENT32F:
                    return MTLPixelFormatR32Float;
                case GL_RG:
                case GL_RG8:
                    return MTLPixelFormatRG8Unorm;
                case GL_RG16F:
                    return MTLPixelFormatRG16Float;
                case GL_RG32F:
                    return MTLPixelFormatRG32Float;
                case GL_RGB16F:
                case GL_RGBA16F:
                    return MTLPixelFormatRGBA16Float;
                case GL_RGB32F:
                case GL_RGBA32F:
                    return MTLPixelFormatRGBA32Float;
                default:
                    return MTLPixelFormatRGBA8Unorm;
            }
        }

        MTLTextureType toTextureType(ShaderCross::TextureBinding::Dimension dimension)
        {
            switch (dimension)
            {
                case ShaderCross::TextureBinding::Dimension::Texture1D:
                    return MTLTextureType1D;
                case ShaderCross::TextureBinding::Dimension::Texture3D:
                    return MTLTextureType3D;
                default:
                    return MTLTextureType2D;
            }
        }

        MTLBlendOperation toBlendOperation(osg::BlendEquation::Equation equation)
        {
            switch (equation)
            {
                case osg::BlendEquation::FUNC_SUBTRACT:
                    return MTLBlendOperationSubtract;
                case osg::BlendEquation::FUNC_REVERSE_SUBTRACT:
                    return MTLBlendOperationReverseSubtract;
                case osg::BlendEquation::RGBA_MIN:
                    return MTLBlendOperationMin;
                case osg::BlendEquation::RGBA_MAX:
                    return MTLBlendOperationMax;
                default:
                    return MTLBlendOperationAdd;
            }
        }

        // Writes an osg::Uniform's values at a block member's offsets.
        void packUniform(const ShaderCross::UniformMember& member, const osg::Uniform& uniform, std::vector<char>& block)
        {
            using Type = ShaderCross::UniformMember::Type;
            const unsigned rows = member.mVectorSize;
            const unsigned columns = member.mColumns;
            const unsigned perElement = rows * columns;
            const unsigned elements = std::min(member.mArraySize, uniform.getNumElements());

            const auto write = [&](unsigned element, unsigned column, unsigned row, const void* value) {
                const std::size_t offset = member.mOffset + element * member.mArrayStride + column * member.mMatrixStride
                    + row * 4;
                if (offset + 4 <= block.size())
                    std::memcpy(block.data() + offset, value, 4);
            };

            for (unsigned element = 0; element < elements; ++element)
                for (unsigned column = 0; column < columns; ++column)
                    for (unsigned row = 0; row < rows; ++row)
                    {
                        // OSG stores matrices as OpenGL uploads them: column by column.
                        const unsigned index = element * perElement + column * rows + row;
                        if (member.mType == Type::Float)
                        {
                            const osg::FloatArray* values = uniform.getFloatArray();
                            if (values != nullptr && index < values->size())
                                write(element, column, row, &(*values)[index]);
                        }
                        else if (member.mType == Type::Int || member.mType == Type::Bool)
                        {
                            const osg::IntArray* values = uniform.getIntArray();
                            if (values != nullptr && index < values->size())
                                write(element, column, row, &(*values)[index]);
                        }
                        else if (member.mType == Type::UInt)
                        {
                            const osg::UIntArray* values = uniform.getUIntArray();
                            const osg::IntArray* intValues = uniform.getIntArray();
                            if (values != nullptr && index < values->size())
                                write(element, column, row, &(*values)[index]);
                            else if (intValues != nullptr && index < intValues->size())
                                write(element, column, row, &(*intValues)[index]);
                        }
                    }
        }
    }

    struct PostProcessRenderer::Impl
    {
        struct CompiledProgram
        {
            osg::observer_ptr<const osg::Program> mSource;
            bool mValid = false;
            id<MTLFunction> mVertex = nil;
            id<MTLFunction> mFragment = nil;
            ShaderCross::MslResult mVertexReflection;
            ShaderCross::MslResult mFragmentReflection;
            // Color format, blending, source and destination factors (RGB, alpha), operations (RGB, alpha)
            using PipelineKey = std::tuple<MTLPixelFormat, bool, unsigned, unsigned, unsigned, unsigned, int, int>;
            std::map<PipelineKey, id<MTLRenderPipelineState>> mPipelines;
        };

        id<MTLDevice> mDevice;
        id<MTLLibrary> mLibrary;
        MTLPixelFormat mSceneFormat;
        id<MTLBuffer> mTriangle;
        id<MTLSamplerState> mLinearClamp;

        id<MTLTexture> mSceneColor = nil;
        id<MTLTexture> mSceneNormals = nil;
        // The techniques' inputs, in OpenGL's row order
        id<MTLTexture> mSceneGL = nil;
        id<MTLTexture> mDepthGL = nil;
        id<MTLTexture> mNormalsGL = nil;
        std::array<id<MTLTexture>, 3> mPingPong{};
        id<MTLTexture> mOutput = nil;
        id<MTLTexture> mLuminance = nil;
        std::array<id<MTLTexture>, 2> mAdaptedLuminance{};
        unsigned mLuminanceFrame = 0;

        std::map<const osg::Program*, CompiledProgram> mPrograms;
        std::map<std::string, id<MTLRenderPipelineState>> mOwnPipelines;
        std::set<const osg::Program*> mReportedPrograms;

        id<MTLTexture> makeTarget(MTLPixelFormat format, unsigned width, unsigned height, NSString* label,
            bool mipmapped = false)
        {
            MTLTextureDescriptor* descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                                  width:width
                                                                                                 height:height
                                                                                              mipmapped:mipmapped];
            descriptor.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            descriptor.storageMode = MTLStorageModePrivate;
            id<MTLTexture> texture = [mDevice newTextureWithDescriptor:descriptor];
            texture.label = label;
            return texture;
        }

        static bool matches(id<MTLTexture> texture, unsigned width, unsigned height)
        {
            return texture != nil && texture.width == width && texture.height == height;
        }

        id<MTLRenderPipelineState> getOwnPipeline(
            const char* fragment, std::vector<MTLPixelFormat> formats, bool prepareNormals = false)
        {
            std::string key = fragment;
            for (MTLPixelFormat format : formats)
                key += ":" + std::to_string(static_cast<int>(format));
            if (const auto found = mOwnPipelines.find(key); found != mOwnPipelines.end())
                return found->second;

            MTLFunctionConstantValues* constants = [MTLFunctionConstantValues new];
            [constants setConstantValue:&prepareNormals type:MTLDataTypeBool atIndex:MetalFunctionConstantPrepareNormals];
            MTLRenderPipelineDescriptor* descriptor = [MTLRenderPipelineDescriptor new];
            descriptor.label = @"Post-processing";
            descriptor.vertexFunction = getShaderFunction(mLibrary, "postVertex");
            descriptor.fragmentFunction = getShaderFunction(mLibrary, fragment, constants);
            for (std::size_t i = 0; i < formats.size(); ++i)
                descriptor.colorAttachments[i].pixelFormat = formats[i];

            NSError* error = nil;
            id<MTLRenderPipelineState> pipeline = [mDevice newRenderPipelineStateWithDescriptor:descriptor error:&error];
            if (pipeline == nil)
                throw std::runtime_error(
                    std::string("Failed to create post-processing pipeline: ") + error.localizedDescription.UTF8String);
            mOwnPipelines.emplace(key, pipeline);
            return pipeline;
        }

        // Draws the fullscreen triangle into target with one of postprocess.metal's fragment functions.
        id<MTLRenderCommandEncoder> beginOwnPass(id<MTLCommandBuffer> commandBuffer, std::vector<id<MTLTexture>> targets,
            NSString* label, NSUInteger level = 0)
        {
            MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
            for (std::size_t i = 0; i < targets.size(); ++i)
            {
                pass.colorAttachments[i].texture = targets[i];
                pass.colorAttachments[i].level = level;
                pass.colorAttachments[i].loadAction = MTLLoadActionDontCare;
                pass.colorAttachments[i].storeAction = MTLStoreActionStore;
            }
            id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:pass];
            encoder.label = label;
            return encoder;
        }

        CompiledProgram& compile(const osg::Program& program)
        {
            CompiledProgram& compiled = mPrograms[&program];
            if (compiled.mSource.get() == &program)
                return compiled;
            compiled = CompiledProgram{};
            compiled.mSource = &program;

            std::string vertexSource;
            std::string fragmentSource;
            bool compute = false;
            for (unsigned i = 0; i < program.getNumShaders(); ++i)
            {
                const osg::Shader* shader = program.getShader(i);
                if (shader->getType() == osg::Shader::VERTEX)
                    vertexSource = shader->getShaderSource();
                else if (shader->getType() == osg::Shader::FRAGMENT)
                    fragmentSource = shader->getShaderSource();
                else if (shader->getType() == osg::Shader::COMPUTE)
                    compute = true;
            }

            const auto report = [&](const std::string& message) {
                if (mReportedPrograms.insert(&program).second)
                    Log(Debug::Error) << "Post-processing technique " << program.getName() << ": " << message;
            };
            if (compute || vertexSource.empty() || fragmentSource.empty())
            {
                report("compute passes are not supported by the Metal renderer");
                return compiled;
            }

            // Every pass renders in OpenGL's row order, so its gl_FragCoord matches OpenGL's. The stages are linked
            // together so that their varyings get matching locations.
            ShaderCross::MslProgram msl = ShaderCross::compileGlslProgramToMsl(
                vertexSource, fragmentSource, program.getName(), { .mFlipVertexY = true });
            compiled.mVertexReflection = std::move(msl.mVertex);
            compiled.mFragmentReflection = std::move(msl.mFragment);
            for (const ShaderCross::MslResult* stage : { &compiled.mVertexReflection, &compiled.mFragmentReflection })
                if (!stage->mSuccess)
                {
                    report(stage->mLog);
                    return compiled;
                }

            const auto makeFunction = [&](const ShaderCross::MslResult& msl) -> id<MTLFunction> {
                NSError* error = nil;
                id<MTLLibrary> library = [mDevice newLibraryWithSource:[NSString stringWithUTF8String:msl.mSource.c_str()]
                                                               options:nil
                                                                 error:&error];
                if (library == nil)
                {
                    report(error.localizedDescription.UTF8String);
                    return nil;
                }
                return [library newFunctionWithName:[NSString stringWithUTF8String:msl.mEntryPoint.c_str()]];
            };
            compiled.mVertex = makeFunction(compiled.mVertexReflection);
            compiled.mFragment = makeFunction(compiled.mFragmentReflection);
            compiled.mValid = compiled.mVertex != nil && compiled.mFragment != nil;
            return compiled;
        }

        id<MTLRenderPipelineState> getPipeline(
            CompiledProgram& program, MTLPixelFormat format, const osg::StateSet& passState)
        {
            const auto* blendFunc
                = static_cast<const osg::BlendFunc*>(passState.getAttribute(osg::StateAttribute::BLENDFUNC));
            const auto* blendEquation
                = static_cast<const osg::BlendEquation*>(passState.getAttribute(osg::StateAttribute::BLENDEQUATION));
            const CompiledProgram::PipelineKey key{ format, blendFunc != nullptr,
                blendFunc != nullptr ? blendFunc->getSource() : 0u,
                blendFunc != nullptr ? blendFunc->getDestination() : 0u,
                blendFunc != nullptr ? blendFunc->getSourceAlpha() : 0u,
                blendFunc != nullptr ? blendFunc->getDestinationAlpha() : 0u,
                blendEquation != nullptr ? static_cast<int>(blendEquation->getEquationRGB()) : 0,
                blendEquation != nullptr ? static_cast<int>(blendEquation->getEquationAlpha()) : 0 };
            if (const auto found = program.mPipelines.find(key); found != program.mPipelines.end())
                return found->second;

            MTLRenderPipelineDescriptor* descriptor = [MTLRenderPipelineDescriptor new];
            descriptor.label = [NSString stringWithUTF8String:program.mSource.get() != nullptr
                    ? program.mSource->getName().c_str()
                    : "Post-processing"];
            descriptor.vertexFunction = program.mVertex;
            descriptor.fragmentFunction = program.mFragment;
            // The vertex shader's single input is the triangle's corner.
            if (!program.mVertexReflection.mInputs.empty())
            {
                MTLVertexDescriptor* vertexDescriptor = [MTLVertexDescriptor vertexDescriptor];
                const NSUInteger location = program.mVertexReflection.mInputs.front().mLocation;
                vertexDescriptor.attributes[location].format = MTLVertexFormatFloat2;
                vertexDescriptor.attributes[location].bufferIndex = sVertexBuffer;
                vertexDescriptor.layouts[sVertexBuffer].stride = sizeof(float) * 2;
                descriptor.vertexDescriptor = vertexDescriptor;
            }
            MTLRenderPipelineColorAttachmentDescriptor* color = descriptor.colorAttachments[0];
            color.pixelFormat = format;
            if (blendFunc != nullptr)
            {
                color.blendingEnabled = YES;
                color.sourceRGBBlendFactor = toBlendFactor(blendFunc->getSource());
                color.destinationRGBBlendFactor = toBlendFactor(blendFunc->getDestination());
                color.sourceAlphaBlendFactor = toBlendFactor(blendFunc->getSourceAlpha());
                color.destinationAlphaBlendFactor = toBlendFactor(blendFunc->getDestinationAlpha());
                if (blendEquation != nullptr)
                {
                    color.rgbBlendOperation = toBlendOperation(blendEquation->getEquationRGB());
                    color.alphaBlendOperation = toBlendOperation(blendEquation->getEquationAlpha());
                }
            }

            NSError* error = nil;
            id<MTLRenderPipelineState> pipeline = [mDevice newRenderPipelineStateWithDescriptor:descriptor error:&error];
            if (pipeline == nil && mReportedPrograms.insert(program.mSource.get()).second)
                Log(Debug::Error) << "Post-processing pipeline " << descriptor.label.UTF8String << ": "
                                  << error.localizedDescription.UTF8String;
            program.mPipelines.emplace(key, pipeline);
            return pipeline;
        }

        void ensureTargets(unsigned width, unsigned height, bool normals)
        {
            if (!matches(mSceneGL, width, height))
            {
                mSceneGL = makeTarget(mSceneFormat, width, height, @"Post-processing scene");
                mDepthGL = makeTarget(sDepthFormat, width, height, @"Post-processing depth");
                mOutput = makeTarget(mSceneFormat, width, height, @"Post-processing output");
                for (auto& texture : mPingPong)
                    texture = makeTarget(mSceneFormat, width, height, @"Post-processing ping-pong");
                mNormalsGL = nil;
            }
            if (normals && !matches(mNormalsGL, width, height))
                mNormalsGL = makeTarget(sNormalsFormat, width, height, @"Post-processing normals");
        }

        void prepare(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> sceneDepth, bool normals)
        {
            std::vector<id<MTLTexture>> targets{ mSceneGL, mDepthGL };
            std::vector<MTLPixelFormat> formats{ mSceneFormat, sDepthFormat };
            if (normals)
            {
                targets.push_back(mNormalsGL);
                formats.push_back(sNormalsFormat);
            }
            id<MTLRenderCommandEncoder> encoder = beginOwnPass(commandBuffer, targets, @"Post-processing inputs");
            [encoder setRenderPipelineState:getOwnPipeline("postPrepare", formats, normals)];
            [encoder setFragmentTexture:mSceneColor atIndex:0];
            [encoder setFragmentTexture:sceneDepth atIndex:1];
            if (normals)
                [encoder setFragmentTexture:mSceneNormals atIndex:2];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [encoder endEncoding];
        }

        // The average scene luminance, adapted over time, as LuminanceCalculator computes it
        id<MTLTexture> computeLuminance(id<MTLCommandBuffer> commandBuffer, double frameDuration)
        {
            const unsigned width = std::max<unsigned>(1, static_cast<unsigned>(mSceneGL.width / 2));
            const unsigned height = std::max<unsigned>(1, static_cast<unsigned>(mSceneGL.height / 2));
            if (!matches(mLuminance, width, height))
            {
                mLuminance = makeTarget(sLuminanceFormat, width, height, @"Scene luminance", true);
                for (auto& adapted : mAdaptedLuminance)
                {
                    adapted = makeTarget(sLuminanceFormat, 1, 1, @"Adapted luminance");
                    MTLRenderPassDescriptor* clear = [MTLRenderPassDescriptor renderPassDescriptor];
                    clear.colorAttachments[0].texture = adapted;
                    clear.colorAttachments[0].loadAction = MTLLoadActionClear;
                    clear.colorAttachments[0].storeAction = MTLStoreActionStore;
                    clear.colorAttachments[0].clearColor = MTLClearColorMake(1, 0, 0, 1);
                    [[commandBuffer renderCommandEncoderWithDescriptor:clear] endEncoding];
                }
            }

            id<MTLRenderCommandEncoder> encoder = beginOwnPass(commandBuffer, { mLuminance }, @"Scene luminance");
            [encoder setRenderPipelineState:getOwnPipeline("postLuminance", { sLuminanceFormat })];
            const simd_float2 size = simd_make_float2(width, height);
            [encoder setFragmentBytes:&size length:sizeof(size) atIndex:0];
            [encoder setFragmentTexture:mSceneGL atIndex:0];
            [encoder setFragmentSamplerState:mLinearClamp atIndex:0];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [encoder endEncoding];

            id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
            [blit generateMipmapsForTexture:mLuminance];
            [blit endEncoding];

            const id<MTLTexture> previous = mAdaptedLuminance[mLuminanceFrame % 2];
            const id<MTLTexture> current = mAdaptedLuminance[++mLuminanceFrame % 2];
            encoder = beginOwnPass(commandBuffer, { current }, @"Adapted luminance");
            [encoder setRenderPipelineState:getOwnPipeline("postResolveLuminance", { sLuminanceFormat })];
            const simd_float2 params
                = simd_make_float2(static_cast<float>(frameDuration), Settings::postProcessing().mAutoExposureSpeed);
            [encoder setFragmentBytes:&params length:sizeof(params) atIndex:0];
            [encoder setFragmentTexture:mLuminance atIndex:0];
            [encoder setFragmentTexture:previous atIndex:1];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [encoder endEncoding];
            return current;
        }

        struct Inputs
        {
            id<MTLTexture> mLastShader;
            id<MTLTexture> mLastPass;
            id<MTLTexture> mEyeAdaptation;
        };

        void bindUniforms(id<MTLRenderCommandEncoder> encoder, bool vertex, const ShaderCross::MslResult& stage,
            const std::vector<const osg::StateSet*>& stateSets, const std::vector<char>& builtins)
        {
            for (const ShaderCross::UniformBlock& block : stage.mUniformBlocks)
            {
                // Reflection reports the last member's end. The GPU binding includes the std140 block's tail padding.
                constexpr std::size_t alignment = 16;
                const std::size_t size = std::max<std::size_t>(block.mSize, alignment);
                const std::size_t paddedSize = (size + alignment - 1) / alignment * alignment;
                std::vector<char> data(paddedSize, 0);
                if (block.mName == "_data")
                    std::memcpy(data.data(), builtins.data(), std::min(data.size(), builtins.size()));
                else
                    for (const ShaderCross::UniformMember& member : block.mMembers)
                        for (const osg::StateSet* stateSet : stateSets)
                            if (const osg::Uniform* uniform = stateSet != nullptr ? stateSet->getUniform(member.mName)
                                                                                 : nullptr)
                            {
                                packUniform(member, *uniform, data);
                                break;
                            }
                if (vertex)
                    [encoder setVertexBytes:data.data() length:data.size() atIndex:block.mBuffer];
                else
                    [encoder setFragmentBytes:data.data() length:data.size() atIndex:block.mBuffer];
            }
        }

        void bindTextures(id<MTLRenderCommandEncoder> encoder, bool vertex, const ShaderCross::MslResult& stage,
            const std::vector<const osg::StateSet*>& stateSets, const Inputs& inputs, TextureCache& textures)
        {
            for (const ShaderCross::TextureBinding& binding : stage.mTextures)
            {
                id<MTLTexture> texture = nil;
                id<MTLSamplerState> sampler = mLinearClamp;
                if (binding.mName == "omw_SamplerLastShader")
                    texture = inputs.mLastShader;
                else if (binding.mName == "omw_SamplerLastPass")
                    texture = inputs.mLastPass;
                else if (binding.mName == "omw_SamplerDepth")
                    texture = mDepthGL;
                else if (binding.mName == "omw_SamplerNormals")
                    texture = mNormalsGL;
                else if (binding.mName == "omw_EyeAdaptation")
                    texture = inputs.mEyeAdaptation;
                else
                {
                    // User textures and render targets are bound to the unit their sampler uniform names.
                    for (const osg::StateSet* stateSet : stateSets)
                    {
                        const osg::Uniform* uniform = stateSet != nullptr ? stateSet->getUniform(binding.mName) : nullptr;
                        int unit = -1;
                        if (uniform == nullptr || !uniform->get(unit) || unit < 0)
                            continue;
                        for (const osg::StateSet* owner : stateSets)
                        {
                            auto* osgTexture = owner != nullptr
                                ? const_cast<osg::Texture*>(static_cast<const osg::Texture*>(
                                    owner->getTextureAttribute(static_cast<unsigned>(unit), osg::StateAttribute::TEXTURE)))
                                : nullptr;
                            if (osgTexture == nullptr)
                                continue;
                            texture = textures.getTexture(*osgTexture);
                            sampler = textures.getSampler(*osgTexture);
                            break;
                        }
                        break;
                    }
                }
                const MTLTextureType type = toTextureType(binding.mDimension);
                if (texture == nil || texture.textureType != type)
                {
                    texture = textures.getFallbackTexture(type);
                    sampler = mLinearClamp;
                }
                if (vertex)
                {
                    [encoder setVertexTexture:texture atIndex:binding.mTexture];
                    [encoder setVertexSamplerState:sampler atIndex:binding.mSampler];
                }
                else
                {
                    [encoder setFragmentTexture:texture atIndex:binding.mTexture];
                    [encoder setFragmentSamplerState:sampler atIndex:binding.mSampler];
                }
            }
        }
    };

    PostProcessRenderer::PostProcessRenderer(id<MTLDevice> device, id<MTLLibrary> library, MTLPixelFormat sceneFormat)
        : mImpl(std::make_unique<Impl>())
    {
        mImpl->mDevice = device;
        mImpl->mLibrary = library;
        mImpl->mSceneFormat = sceneFormat;
        // As PingPongCanvas's triangle, covering the target
        const float triangle[] = { -1.f, -1.f, -1.f, 3.f, 3.f, -1.f };
        mImpl->mTriangle = [device newBufferWithBytes:triangle
                                               length:sizeof(triangle)
                                              options:MTLResourceStorageModeShared];
        MTLSamplerDescriptor* sampler = [MTLSamplerDescriptor new];
        sampler.minFilter = MTLSamplerMinMagFilterLinear;
        sampler.magFilter = MTLSamplerMinMagFilterLinear;
        sampler.sAddressMode = MTLSamplerAddressModeClampToEdge;
        sampler.tAddressMode = MTLSamplerAddressModeClampToEdge;
        mImpl->mLinearClamp = [device newSamplerStateWithDescriptor:sampler];
    }

    PostProcessRenderer::~PostProcessRenderer() = default;

    bool PostProcessRenderer::isActive(const Fx::Canvas* canvas)
    {
        if (canvas == nullptr || !canvas->getPostProcessing())
            return false;
        const Fx::FlagsType mask = canvas->getMask();
        return std::any_of(canvas->getPasses().begin(), canvas->getPasses().end(),
            [&](const Fx::DispatchNode& node) { return (node.mFlags & mask) == 0; });
    }

    id<MTLTexture> PostProcessRenderer::getSceneColor(unsigned width, unsigned height)
    {
        if (!Impl::matches(mImpl->mSceneColor, width, height))
            mImpl->mSceneColor = mImpl->makeTarget(mImpl->mSceneFormat, width, height, @"Scene");
        return mImpl->mSceneColor;
    }

    id<MTLTexture> PostProcessRenderer::getSceneNormals(unsigned width, unsigned height)
    {
        if (!Impl::matches(mImpl->mSceneNormals, width, height))
            mImpl->mSceneNormals = mImpl->makeTarget(sNormalsFormat, width, height, @"Scene normals");
        return mImpl->mSceneNormals;
    }

    void PostProcessRenderer::render(const Fx::Canvas& canvas, id<MTLCommandBuffer> commandBuffer,
        id<MTLTexture> sceneDepth, id<MTLTexture> screen, double frameDuration, TextureCache& textures)
    {
        Impl& impl = *mImpl;
        const unsigned width = static_cast<unsigned>(impl.mSceneColor.width);
        const unsigned height = static_cast<unsigned>(impl.mSceneColor.height);
        const bool normals = canvas.getNormals() && Impl::matches(impl.mSceneNormals, width, height);
        impl.ensureTargets(width, height, normals);
        impl.prepare(commandBuffer, sceneDepth, normals);
        if (!normals)
            impl.mNormalsGL = nil;

        Impl::Inputs inputs{ impl.mSceneGL, impl.mSceneGL, nil };
        if (canvas.getCalculateAvgLum())
            inputs.mEyeAdaptation = impl.computeLuminance(commandBuffer, frameDuration);

        // Created or resized render targets start from their clear color.
        for (const Fx::Types::RenderTarget& attachment : canvas.takeDirtyAttachments())
        {
            const auto [w, h] = attachment.mSize.get(static_cast<int>(width), static_cast<int>(height));
            id<MTLTexture> target = textures.getRenderTarget(*attachment.mTarget, static_cast<unsigned>(std::max(w, 1)),
                static_cast<unsigned>(std::max(h, 1)), attachment.mMipMap, nullptr,
                toPixelFormat(attachment.mTarget->getInternalFormat()));
            MTLRenderPassDescriptor* clear = [MTLRenderPassDescriptor renderPassDescriptor];
            clear.colorAttachments[0].texture = target;
            clear.colorAttachments[0].loadAction = MTLLoadActionClear;
            clear.colorAttachments[0].storeAction = MTLStoreActionStore;
            const osg::Vec4f& c = attachment.mClearColor;
            clear.colorAttachments[0].clearColor = MTLClearColorMake(c.r(), c.g(), c.b(), c.a());
            [[commandBuffer renderCommandEncoderWithDescriptor:clear] endEncoding];
        }

        const std::vector<char> builtins = canvas.getStateUpdater() != nullptr
            ? canvas.getStateUpdater()->getUniformBlockData()
            : std::vector<char>();

        // The ping-pong order of PingPongCanvas::drawImplementation
        constexpr std::array<std::array<int, 2>, 3> buffers = { { { 1, 2 }, { 0, 2 }, { 0, 1 } } };
        std::array<int, 2> buffer = buffers[0];
        int lastDraw = -1;
        int lastShader = -1;
        bool resolved = false;

        const Fx::DispatchArray& passes = canvas.getPasses();
        std::vector<std::size_t> filtered;
        for (std::size_t i = 0; i < passes.size(); ++i)
            if ((passes[i].mFlags & canvas.getMask()) == 0)
                filtered.push_back(i);

        for (const std::size_t index : filtered)
        {
            const Fx::DispatchNode& node = passes[index];
            for (std::size_t passIndex = 0; passIndex < node.mPasses.size(); ++passIndex)
            {
                const Fx::DispatchNode::SubPass& pass = node.mPasses[passIndex];
                const bool lastPass = passIndex == node.mPasses.size() - 1;
                inputs.mLastShader = lastShader < 0 ? impl.mSceneGL : impl.mPingPong[lastShader];
                inputs.mLastPass = lastDraw < 0 ? impl.mSceneGL : impl.mPingPong[lastDraw];

                id<MTLTexture> target;
                if (pass.mRenderTexture != nullptr)
                {
                    const auto [w, h] = pass.mSize.get(static_cast<int>(width), static_cast<int>(height));
                    target = textures.getRenderTarget(*pass.mRenderTexture, static_cast<unsigned>(std::max(w, 1)),
                        static_cast<unsigned>(std::max(h, 1)), pass.mMipMap, nullptr,
                        toPixelFormat(pass.mRenderTexture->getInternalFormat()));
                }
                else if (pass.mResolve && index == filtered.back())
                {
                    target = impl.mOutput;
                    resolved = true;
                }
                else if (lastPass)
                {
                    lastDraw = lastShader = buffer[0];
                    target = impl.mPingPong[buffer[0]];
                    buffer = buffers[lastShader];
                }
                else
                {
                    target = impl.mPingPong[buffer[0]];
                    lastDraw = buffer[0];
                    std::swap(buffer[0], buffer[1]);
                }

                const auto* program
                    = static_cast<const osg::Program*>(pass.mStateSet->getAttribute(osg::StateAttribute::PROGRAM));
                Impl::CompiledProgram* compiled = program != nullptr ? &impl.compile(*program) : nullptr;
                id<MTLRenderPipelineState> pipeline = compiled != nullptr && compiled->mValid
                    ? impl.getPipeline(*compiled, target.pixelFormat, *pass.mStateSet)
                    : nil;
                if (pipeline == nil)
                    continue;

                MTLRenderPassDescriptor* descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
                descriptor.colorAttachments[0].texture = target;
                descriptor.colorAttachments[0].loadAction = MTLLoadActionLoad;
                descriptor.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:descriptor];
                encoder.label = [NSString stringWithUTF8String:program->getName().c_str()];
                [encoder setRenderPipelineState:pipeline];
                [encoder setVertexBuffer:impl.mTriangle offset:0 atIndex:sVertexBuffer];

                const std::vector<const osg::StateSet*> stateSets
                    = { pass.mStateSet.get(), node.mRootStateSet.get(), canvas.getSharedStateSet() };
                impl.bindUniforms(encoder, true, compiled->mVertexReflection, stateSets, builtins);
                impl.bindUniforms(encoder, false, compiled->mFragmentReflection, stateSets, builtins);
                impl.bindTextures(encoder, true, compiled->mVertexReflection, stateSets, inputs, textures);
                impl.bindTextures(encoder, false, compiled->mFragmentReflection, stateSets, inputs, textures);
                [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [encoder endEncoding];

                if (pass.mRenderTexture != nullptr && target.mipmapLevelCount > 1)
                {
                    id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
                    [blit generateMipmapsForTexture:target];
                    [blit endEncoding];
                }
            }
        }

        // Show the result, which is in OpenGL's row order.
        id<MTLTexture> result = resolved ? impl.mOutput : (lastShader >= 0 ? impl.mPingPong[lastShader] : impl.mSceneGL);
        id<MTLRenderCommandEncoder> encoder = impl.beginOwnPass(commandBuffer, { screen }, @"Post-processing result");
        [encoder setRenderPipelineState:impl.getOwnPipeline("postPresent", { screen.pixelFormat })];
        [encoder setFragmentTexture:result atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [encoder endEncoding];
    }
}
