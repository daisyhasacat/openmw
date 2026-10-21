#include "guirenderer.hpp"

#include <cstring>
#include <stdexcept>

#include <MyGUI_VertexData.h>

#include <osg/BlendFunc>
#include <osg/StateSet>
#include <osg/Texture2D>

#include <components/myguiplatform/myguirendermanager.hpp>

#include "blendfactor.hpp"
#include "frameallocator.hpp"
#include "shaderlibrary.hpp"
#include "texturecache.hpp"

namespace Metal
{
    namespace
    {
        // Above the indices SPIRV-Cross assigns to shader resources, so vertex data never collides with them.
        constexpr NSUInteger sVertexBufferIndex = 30;

        // Attribute locations used by core/gui.vert, following OSG's attribute aliasing.
        constexpr NSUInteger sPositionAttribute = 0;
        constexpr NSUInteger sColorAttribute = 3;
        constexpr NSUInteger sTexCoordAttribute = 8;

        static_assert(sizeof(MyGUI::Vertex) == 24);
    }

    GuiRenderer::GuiRenderer(id<MTLDevice> device, MTLPixelFormat colorFormat, MTLPixelFormat depthFormat,
        const std::filesystem::path& shaderPath)
        : mDevice(device)
        , mColorFormat(colorFormat)
        , mDepthFormat(depthFormat)
        , mVertexFunction(compileShaderFunction(device, shaderPath / "core" / "gui.vert"))
        , mFragmentFunction(compileShaderFunction(device, shaderPath / "core" / "gui.frag"))
    {
        MTLDepthStencilDescriptor* depthDescriptor = [MTLDepthStencilDescriptor new];
        depthDescriptor.depthCompareFunction = MTLCompareFunctionAlways;
        depthDescriptor.depthWriteEnabled = NO;
        mDepthState = [mDevice newDepthStencilStateWithDescriptor:depthDescriptor];
    }

    GuiRenderer::BlendKey GuiRenderer::getBlendKey(const osg::StateSet* stateSet)
    {
        // Without a BlendFunc, the GUI inherits OSG's default one.
        const osg::BlendFunc* blendFunc = stateSet != nullptr
            ? static_cast<const osg::BlendFunc*>(stateSet->getAttribute(osg::StateAttribute::BLENDFUNC))
            : nullptr;
        if (blendFunc == nullptr)
            return { osg::BlendFunc::SRC_ALPHA, osg::BlendFunc::ONE_MINUS_SRC_ALPHA, osg::BlendFunc::SRC_ALPHA,
                osg::BlendFunc::ONE_MINUS_SRC_ALPHA };

        return { blendFunc->getSource(), blendFunc->getDestination(), blendFunc->getSourceAlpha(),
            blendFunc->getDestinationAlpha() };
    }

    id<MTLRenderPipelineState> GuiRenderer::getPipeline(const BlendKey& key)
    {
        const auto found = mPipelines.find(key);
        if (found != mPipelines.end())
            return found->second;

        MTLVertexDescriptor* vertexDescriptor = [MTLVertexDescriptor vertexDescriptor];
        vertexDescriptor.attributes[sPositionAttribute].format = MTLVertexFormatFloat3;
        vertexDescriptor.attributes[sPositionAttribute].offset = offsetof(MyGUI::Vertex, x);
        vertexDescriptor.attributes[sPositionAttribute].bufferIndex = sVertexBufferIndex;
        vertexDescriptor.attributes[sColorAttribute].format = MTLVertexFormatUChar4Normalized;
        vertexDescriptor.attributes[sColorAttribute].offset = offsetof(MyGUI::Vertex, colour);
        vertexDescriptor.attributes[sColorAttribute].bufferIndex = sVertexBufferIndex;
        vertexDescriptor.attributes[sTexCoordAttribute].format = MTLVertexFormatFloat2;
        vertexDescriptor.attributes[sTexCoordAttribute].offset = offsetof(MyGUI::Vertex, u);
        vertexDescriptor.attributes[sTexCoordAttribute].bufferIndex = sVertexBufferIndex;
        vertexDescriptor.layouts[sVertexBufferIndex].stride = sizeof(MyGUI::Vertex);

        MTLRenderPipelineDescriptor* descriptor = [MTLRenderPipelineDescriptor new];
        descriptor.label = @"GUI";
        descriptor.vertexFunction = mVertexFunction;
        descriptor.fragmentFunction = mFragmentFunction;
        descriptor.vertexDescriptor = vertexDescriptor;
        descriptor.depthAttachmentPixelFormat = mDepthFormat;

        MTLRenderPipelineColorAttachmentDescriptor* color = descriptor.colorAttachments[0];
        color.pixelFormat = mColorFormat;
        color.blendingEnabled = YES;
        color.sourceRGBBlendFactor = toBlendFactor(std::get<0>(key));
        color.destinationRGBBlendFactor = toBlendFactor(std::get<1>(key));
        color.sourceAlphaBlendFactor = toBlendFactor(std::get<2>(key));
        color.destinationAlphaBlendFactor = toBlendFactor(std::get<3>(key));

        NSError* error = nil;
        id<MTLRenderPipelineState> pipeline = [mDevice newRenderPipelineStateWithDescriptor:descriptor error:&error];
        if (pipeline == nil)
            throw std::runtime_error(
                std::string("Failed to create GUI pipeline: ") + error.localizedDescription.UTF8String);

        mPipelines.emplace(key, pipeline);
        return pipeline;
    }

    void GuiRenderer::draw(id<MTLRenderCommandEncoder> encoder, FrameAllocator& allocator, TextureCache& textures,
        unsigned width, unsigned height)
    {
        MyGUIPlatform::RenderManager* renderManager = MyGUIPlatform::RenderManager::getInstancePtr();
        if (renderManager == nullptr)
            return;

        [encoder pushDebugGroup:@"GUI"];
        [encoder setViewport:MTLViewport{ 0, 0, static_cast<double>(width), static_cast<double>(height), 0, 1 }];
        [encoder setCullMode:MTLCullModeNone];
        [encoder setDepthStencilState:mDepthState];

        id<MTLRenderPipelineState> boundPipeline = nil;

        renderManager->drawBatches([&](const MyGUI::Vertex* vertices, std::size_t count, osg::Texture2D* texture,
                                       osg::StateSet* stateSet) {
            if (count == 0)
                return;

            id<MTLRenderPipelineState> pipeline = getPipeline(getBlendKey(stateSet));
            if (pipeline != boundPipeline)
            {
                [encoder setRenderPipelineState:pipeline];
                boundPipeline = pipeline;
            }

            const std::size_t size = count * sizeof(MyGUI::Vertex);
            const FrameAllocator::Allocation allocation = allocator.allocate(size);
            std::memcpy(allocation.mData, vertices, size);
            [encoder setVertexBuffer:allocation.mBuffer offset:allocation.mOffset atIndex:sVertexBufferIndex];

            id<MTLTexture> metalTexture = texture != nullptr ? textures.getTexture(*texture) : nil;
            id<MTLSamplerState> sampler = nil;
            if (metalTexture != nil)
                sampler = textures.getSampler(*texture);
            else
            {
                metalTexture = textures.getFallbackTexture();
                sampler = textures.getFallbackSampler();
            }
            [encoder setFragmentTexture:metalTexture atIndex:0];
            [encoder setFragmentSamplerState:sampler atIndex:0];

            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:count];
        });

        [encoder popDebugGroup];
    }
}
