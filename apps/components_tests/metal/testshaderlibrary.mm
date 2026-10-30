#include <components/metal/shaderlibrary.hpp>

#include <shaderinterface.h>

#include <gtest/gtest.h>

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <cstdint>
#include <filesystem>
#include <string>
#include <vector>

namespace
{
    // Mirrors the pipelines Metal::SceneRenderer and Metal::GuiRenderer create, so that a shader whose function
    // constants, attributes or bindings do not match the renderer fails here rather than in the game.
    class MetalShaderLibraryTest : public ::testing::Test
    {
    protected:
        void SetUp() override
        {
            mDevice = MTLCreateSystemDefaultDevice();
            if (mDevice == nil)
                GTEST_SKIP() << "No Metal device";

            // components-tests runs from OpenMW.app/Contents/MacOS, next to the game's resources.
            const std::filesystem::path resources = [[NSBundle mainBundle] resourcePath].UTF8String;
            const std::filesystem::path shaders = resources / "resources" / "shaders";
            if (!std::filesystem::exists(shaders / "metal" / "openmw.metallib"))
                GTEST_SKIP() << "No shader library in " << shaders;
            mLibrary = Metal::loadShaderLibrary(mDevice, shaders);
        }

        struct WorldVariant
        {
            bool mAlphaTest = false;
            bool mClipPlanes = false;
            int mShaderMode = MetalShaderModeSurface;
            bool mLit = true;
            bool mPointLights = false;
            std::uint32_t mMaps = 0;
            int mUVChannels = 2;
            bool mPoints = false;
            int mShadowMaps = 0;
            // Depth-only, as shadow map casting
            bool mDepthOnly = false;
            // Writes view space normals to a second attachment, for post-processing
            bool mNormalsOutput = false;
        };

        id<MTLRenderPipelineState> expectWorldPipeline(const WorldVariant& variant, bool legacyShadow = false)
        {
            MTLFunctionConstantValues* constants = [MTLFunctionConstantValues new];
            [constants setConstantValue:&variant.mAlphaTest
                                   type:MTLDataTypeBool
                                atIndex:MetalFunctionConstantAlphaTest];
            [constants setConstantValue:&variant.mClipPlanes
                                   type:MTLDataTypeBool
                                atIndex:MetalFunctionConstantClipPlanes];
            [constants setConstantValue:&variant.mShaderMode
                                   type:MTLDataTypeInt
                                atIndex:MetalFunctionConstantShaderMode];
            [constants setConstantValue:&variant.mLit type:MTLDataTypeBool atIndex:MetalFunctionConstantLit];
            [constants setConstantValue:&variant.mPointLights
                                   type:MTLDataTypeBool
                                atIndex:MetalFunctionConstantPointLights];
            [constants setConstantValue:&variant.mMaps type:MTLDataTypeUInt atIndex:MetalFunctionConstantMaps];
            [constants setConstantValue:&variant.mUVChannels
                                   type:MTLDataTypeInt
                                atIndex:MetalFunctionConstantUVChannels];
            [constants setConstantValue:&variant.mShadowMaps
                                   type:MTLDataTypeInt
                                atIndex:MetalFunctionConstantShadowMaps];
            [constants setConstantValue:&variant.mNormalsOutput
                                   type:MTLDataTypeBool
                                atIndex:MetalFunctionConstantNormalsOutput];

            // As SceneRenderer: attribute i reads buffer 30 - i; channels 2 and 3 and the tangent only when used.
            MTLVertexDescriptor* vertexDescriptor = [MTLVertexDescriptor vertexDescriptor];
            const MTLVertexFormat formats[]
                = { MTLVertexFormatFloat3, MTLVertexFormatFloat3, MTLVertexFormatFloat4, MTLVertexFormatFloat2,
                      MTLVertexFormatFloat2, MTLVertexFormatFloat2, MTLVertexFormatFloat2, MTLVertexFormatFloat4 };
            const unsigned strides[] = { 12, 12, 16, 8, 8, 8, 8, 16 };
            const bool shadow = variant.mShaderMode == MetalShaderModeShadowCast && !legacyShadow;
            const bool present[] = { true, !shadow, !shadow || variant.mAlphaTest, !shadow || variant.mAlphaTest,
                !shadow, !shadow && variant.mUVChannels > 2, !shadow && variant.mUVChannels > 3,
                !shadow && (variant.mMaps & MetalMapNormal) != 0 };
            for (NSUInteger i = 0; i < 8; ++i)
            {
                if (!present[i])
                    continue;
                vertexDescriptor.attributes[i].format = formats[i];
                vertexDescriptor.attributes[i].bufferIndex = 30 - i;
                vertexDescriptor.layouts[30 - i].stride = strides[i];
            }

            MTLRenderPipelineDescriptor* descriptor = [MTLRenderPipelineDescriptor new];
            descriptor.vertexFunction = Metal::getShaderFunction(mLibrary,
                shadow ? (variant.mPoints ? "shadowPointVertex" : "shadowVertex")
                       : (variant.mPoints ? "worldPointVertex" : "worldVertex"),
                constants);
            // As SceneRenderer: shadow casters without an alpha test have no fragment function.
            if (variant.mShaderMode == MetalShaderModeShadowCast)
                descriptor.fragmentFunction
                    = variant.mAlphaTest ? Metal::getShaderFunction(mLibrary, "shadowCastFragment", constants) : nil;
            else
                descriptor.fragmentFunction = Metal::getShaderFunction(mLibrary, "worldFragment", constants);
            descriptor.vertexDescriptor = vertexDescriptor;
            if (!variant.mDepthOnly)
                descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            if (variant.mNormalsOutput)
                descriptor.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA16Float;
            descriptor.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;

            NSError* error = nil;
            id<MTLRenderPipelineState> pipeline =
                [mDevice newRenderPipelineStateWithDescriptor:descriptor error:&error];
            EXPECT_NE(pipeline, nil) << "maps " << variant.mMaps << ", mode " << variant.mShaderMode << ", channels "
                                     << variant.mUVChannels << ": "
                                     << (error != nil ? error.localizedDescription.UTF8String : "");
            return pipeline;
        }

        id<MTLDevice> mDevice = nil;
        id<MTLLibrary> mLibrary = nil;
    };

    TEST_F(MetalShaderLibraryTest, builds_surface_sky_and_portal_variants)
    {
        for (int mode : { MetalShaderModeSurface, MetalShaderModeSky, MetalShaderModePortal })
            for (bool lit : { false, true })
                for (bool discards : { false, true })
                {
                    WorldVariant variant;
                    variant.mShaderMode = mode;
                    variant.mLit = lit;
                    variant.mPointLights = lit;
                    variant.mAlphaTest = discards;
                    variant.mClipPlanes = discards;
                    expectWorldPipeline(variant);
                }
    }

    TEST_F(MetalShaderLibraryTest, builds_every_material_map_alone_and_together)
    {
        const std::vector<std::uint32_t> mapSets = { MetalMapDark, MetalMapDetail, MetalMapDecal, MetalMapEmissive,
            MetalMapNormal, MetalMapBump | MetalMapEnv, MetalMapSpecular, MetalMapGloss | MetalMapEnv, MetalMapEnv,
            MetalMapEnv | MetalMapPreLightEnv, MetalMapNormal | MetalMapNormalHeight,
            MetalMapNormal | MetalMapReconstructNormalZ, MetalMapNormal | MetalMapEnv | MetalMapBump | MetalMapGloss,
            0xfffu };
        for (const std::uint32_t maps : mapSets)
            for (int channels = 2; channels <= 4; ++channels)
            {
                WorldVariant variant;
                variant.mMaps = maps;
                variant.mUVChannels = channels;
                variant.mPointLights = true;
                expectWorldPipeline(variant);
            }
    }

    TEST_F(MetalShaderLibraryTest, builds_point_variants)
    {
        for (const std::uint32_t maps : { 0u, static_cast<std::uint32_t>(MetalMapNormal | MetalMapEnv) })
        {
            WorldVariant variant;
            variant.mPoints = true;
            variant.mMaps = maps;
            expectWorldPipeline(variant);
        }
    }

    TEST_F(MetalShaderLibraryTest, builds_shadow_receiving_and_casting_variants)
    {
        for (int shadowMaps = 1; shadowMaps <= MetalMaxShadowMaps; ++shadowMaps)
        {
            WorldVariant variant;
            variant.mShadowMaps = shadowMaps;
            variant.mPointLights = true;
            variant.mMaps = MetalMapNormal | MetalMapSpecular;
            expectWorldPipeline(variant);
        }
        for (bool alphaTest : { false, true })
        {
            WorldVariant variant;
            variant.mShaderMode = MetalShaderModeShadowCast;
            variant.mLit = false;
            variant.mAlphaTest = alphaTest;
            variant.mDepthOnly = true;
            expectWorldPipeline(variant);
            variant.mPoints = true;
            expectWorldPipeline(variant);
        }
    }

    TEST_F(MetalShaderLibraryTest, shadow_depth_and_alpha_coverage_match_world_vertex_path)
    {
        // Exercise actual depth output, including texture cutouts, vertex alpha, material alpha and actor fade.
        // The reference uses the world vertex shader that shadow passes used before the optimization.
        constexpr unsigned size = 64;
        const float positions[] = { -1, -1, 0.5f, 1, -1, 0.5f, -1, 1, 0.5f, -1, 1, 0.5f, 1, -1, 0.5f, 1, 1, 0.5f };
        const float normals[18] = {};
        const float colors[] = { 1, 1, 1, 0, 1, 1, 1, 1, 1, 1, 1, 0, 1, 1, 1, 0, 1, 1, 1, 1, 1, 1, 1, 1 };
        const float uv[] = { 0, 0, 1, 0, 0, 1, 0, 1, 1, 0, 1, 1 };
        const void* data[] = { positions, normals, colors, uv, uv };
        const NSUInteger lengths[] = { sizeof(positions), sizeof(normals), sizeof(colors), sizeof(uv), sizeof(uv) };
        id<MTLBuffer> buffers[5];
        for (unsigned i = 0; i < 5; ++i)
            buffers[i] = [mDevice newBufferWithBytes:data[i] length:lengths[i] options:MTLResourceStorageModeShared];
        MTLTextureDescriptor* textureDescriptor =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:2
                                                              height:2
                                                           mipmapped:NO];
        id<MTLTexture> texture = [mDevice newTextureWithDescriptor:textureDescriptor];
        const std::uint32_t pixels[] = { 0x00ffffff, 0xffffffff, 0xffffffff, 0x00ffffff };
        [texture replaceRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0 withBytes:pixels bytesPerRow:8];
        id<MTLSamplerState> sampler = [mDevice newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
        MTLDepthStencilDescriptor* depthDescriptor = [MTLDepthStencilDescriptor new];
        depthDescriptor.depthCompareFunction = MTLCompareFunctionGreater;
        depthDescriptor.depthWriteEnabled = YES;
        id<MTLDepthStencilState> depthState = [mDevice newDepthStencilStateWithDescriptor:depthDescriptor];
        id<MTLCommandQueue> queue = [mDevice newCommandQueue];
        const auto render = [&](id<MTLRenderPipelineState> pipeline, const DrawUniforms& uniforms, bool points) {
            MTLTextureDescriptor* descriptor =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                   width:size
                                                                  height:size
                                                               mipmapped:NO];
            descriptor.storageMode = MTLStorageModePrivate;
            descriptor.usage = MTLTextureUsageRenderTarget;
            id<MTLTexture> depth = [mDevice newTextureWithDescriptor:descriptor];
            MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.depthAttachment.texture = depth;
            pass.depthAttachment.loadAction = MTLLoadActionClear;
            pass.depthAttachment.storeAction = MTLStoreActionStore;
            pass.depthAttachment.clearDepth = 0;
            id<MTLCommandBuffer> command = [queue commandBuffer];
            id<MTLRenderCommandEncoder> encoder = [command renderCommandEncoderWithDescriptor:pass];
            [encoder setRenderPipelineState:pipeline];
            [encoder setDepthStencilState:depthState];
            [encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:0];
            [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];
            for (unsigned i = 0; i < 5; ++i)
                [encoder setVertexBuffer:buffers[i] offset:0 atIndex:30 - i];
            [encoder setFragmentTexture:texture atIndex:0];
            [encoder setFragmentSamplerState:sampler atIndex:0];
            [encoder drawPrimitives:points ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle
                        vertexStart:0
                        vertexCount:6];
            [encoder endEncoding];
            id<MTLBuffer> readback =
                [mDevice newBufferWithLength:size * size * sizeof(float) options:MTLResourceStorageModeShared];
            id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
            [blit copyFromTexture:depth
                             sourceSlice:0
                             sourceLevel:0
                            sourceOrigin:MTLOriginMake(0, 0, 0)
                              sourceSize:MTLSizeMake(size, size, 1)
                                toBuffer:readback
                       destinationOffset:0
                  destinationBytesPerRow:size * sizeof(float)
                destinationBytesPerImage:size * size * sizeof(float)];
            [blit endEncoding];
            [command commit];
            [command waitUntilCompleted];
            EXPECT_EQ(command.status, MTLCommandBufferStatusCompleted);
            const auto* values = static_cast<const float*>(readback.contents);
            return std::vector<float>(values, values + size * size);
        };
        for (bool points : { false, true })
            for (bool alphaTest : { false, true })
            {
                WorldVariant variant;
                variant.mShaderMode = MetalShaderModeShadowCast;
                variant.mLit = false;
                variant.mAlphaTest = alphaTest;
                variant.mDepthOnly = true;
                variant.mPoints = points;
                id<MTLRenderPipelineState> optimized = expectWorldPipeline(variant);
                id<MTLRenderPipelineState> reference = expectWorldPipeline(variant, true);
                ASSERT_NE(optimized, nil);
                ASSERT_NE(reference, nil);
                for (int mode = 0; mode < 4; ++mode)
                {
                    DrawUniforms uniforms{};
                    uniforms.modelViewProjection = matrix_identity_float4x4;
                    uniforms.modelView = matrix_identity_float4x4;
                    uniforms.diffuseTexMatrix = matrix_identity_float4x4;
                    uniforms.materialDiffuse = simd_make_float4(1, 1, 1, mode == 2 ? 0.25f : 1.f);
                    uniforms.materialParams = simd_make_float4(0, 8, mode == 3 ? 0.25f : 1.f, 0);
                    uniforms.alphaTest = simd_make_float4(0.5f, 4, 0, 0); // GL_GREATER
                    uniforms.flags.x = mode == 1 ? 2 : 0; // vertex alpha or material alpha
                    uniforms.flags2.y = mode == 0 ? 1 : 0; // diffuse texture alpha
                    uniforms.flags2.w = 1; // reject translucent casters, including actor fade
                    const std::vector<float> actual = render(optimized, uniforms, points);
                    EXPECT_EQ(actual, render(reference, uniforms, points))
                        << "points " << points << ", alpha test " << alphaTest << ", mode " << mode;
                    if (!points)
                    {
                        const auto covered = std::count_if(actual.begin(), actual.end(), [](float depth) { return depth > 0; });
                        if (!alphaTest)
                            EXPECT_EQ(covered, size * size);
                        else if (mode >= 2)
                            EXPECT_EQ(covered, 0);
                        else
                        {
                            EXPECT_GT(covered, 0);
                            EXPECT_LT(covered, size * size);
                        }
                    }
                }
            }
    }

    TEST_F(MetalShaderLibraryTest, builds_normals_output_variants)
    {
        for (const std::uint32_t maps : { 0u, static_cast<std::uint32_t>(MetalMapNormal | MetalMapSpecular) })
            for (bool alphaTest : { false, true })
            {
                WorldVariant variant;
                variant.mMaps = maps;
                variant.mAlphaTest = alphaTest;
                variant.mPointLights = true;
                variant.mNormalsOutput = true;
                expectWorldPipeline(variant);
            }
    }

    TEST_F(MetalShaderLibraryTest, builds_the_post_processing_pipelines)
    {
        const auto expectPipeline = [&](const char* fragment, std::vector<MTLPixelFormat> formats, bool normals) {
            MTLFunctionConstantValues* constants = [MTLFunctionConstantValues new];
            [constants setConstantValue:&normals type:MTLDataTypeBool atIndex:MetalFunctionConstantPrepareNormals];
            MTLRenderPipelineDescriptor* descriptor = [MTLRenderPipelineDescriptor new];
            descriptor.vertexFunction = Metal::getShaderFunction(mLibrary, "postVertex");
            descriptor.fragmentFunction = Metal::getShaderFunction(mLibrary, fragment, constants);
            for (std::size_t i = 0; i < formats.size(); ++i)
                descriptor.colorAttachments[i].pixelFormat = formats[i];
            NSError* error = nil;
            EXPECT_NE([mDevice newRenderPipelineStateWithDescriptor:descriptor error:&error], nil)
                << fragment << ": " << (error != nil ? error.localizedDescription.UTF8String : "");
        };
        // As PostProcessRenderer
        expectPipeline("postPrepare", { MTLPixelFormatBGRA8Unorm, MTLPixelFormatR32Float }, false);
        expectPipeline(
            "postPrepare", { MTLPixelFormatBGRA8Unorm, MTLPixelFormatR32Float, MTLPixelFormatRGBA16Float }, true);
        expectPipeline("postLuminance", { MTLPixelFormatR16Float }, false);
        expectPipeline("postResolveLuminance", { MTLPixelFormatR16Float }, false);
        expectPipeline("postPresent", { MTLPixelFormatBGRA8Unorm }, false);
    }

    TEST_F(MetalShaderLibraryTest, builds_the_water_pipeline)
    {
        // As SceneRenderer: the water's vertex data has the world attributes; the water shader reads the position.
        MTLVertexDescriptor* vertexDescriptor = [MTLVertexDescriptor vertexDescriptor];
        const MTLVertexFormat formats[] = { MTLVertexFormatFloat3, MTLVertexFormatFloat3, MTLVertexFormatFloat4,
            MTLVertexFormatFloat2, MTLVertexFormatFloat2 };
        const unsigned strides[] = { 12, 12, 16, 8, 8 };
        for (NSUInteger i = 0; i < 5; ++i)
        {
            vertexDescriptor.attributes[i].format = formats[i];
            vertexDescriptor.attributes[i].bufferIndex = 30 - i;
            vertexDescriptor.layouts[30 - i].stride = strides[i];
        }

        MTLRenderPipelineDescriptor* descriptor = [MTLRenderPipelineDescriptor new];
        descriptor.vertexFunction = Metal::getShaderFunction(mLibrary, "waterVertex");
        descriptor.fragmentFunction = Metal::getShaderFunction(mLibrary, "waterFragment");
        descriptor.vertexDescriptor = vertexDescriptor;
        descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        descriptor.colorAttachments[0].blendingEnabled = YES;
        descriptor.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        NSError* error = nil;
        EXPECT_NE([mDevice newRenderPipelineStateWithDescriptor:descriptor error:&error], nil)
            << (error != nil ? error.localizedDescription.UTF8String : "");
    }

    TEST_F(MetalShaderLibraryTest, builds_the_ripple_pipelines)
    {
        for (const char* fragment : { "rippleBlobber", "rippleSimulate" })
        {
            MTLRenderPipelineDescriptor* descriptor = [MTLRenderPipelineDescriptor new];
            descriptor.vertexFunction = Metal::getShaderFunction(mLibrary, "rippleVertex");
            descriptor.fragmentFunction = Metal::getShaderFunction(mLibrary, fragment);
            descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
            NSError* error = nil;
            EXPECT_NE([mDevice newRenderPipelineStateWithDescriptor:descriptor error:&error], nil)
                << fragment << ": " << (error != nil ? error.localizedDescription.UTF8String : "");
        }
    }

    TEST_F(MetalShaderLibraryTest, builds_the_gui_pipeline)
    {
        // As GuiRenderer: MyGUI vertices in buffer 30, with OSG's attribute aliasing.
        MTLVertexDescriptor* vertexDescriptor = [MTLVertexDescriptor vertexDescriptor];
        vertexDescriptor.attributes[0].format = MTLVertexFormatFloat3;
        vertexDescriptor.attributes[0].bufferIndex = 30;
        vertexDescriptor.attributes[3].format = MTLVertexFormatUChar4Normalized;
        vertexDescriptor.attributes[3].offset = 12;
        vertexDescriptor.attributes[3].bufferIndex = 30;
        vertexDescriptor.attributes[8].format = MTLVertexFormatFloat2;
        vertexDescriptor.attributes[8].offset = 16;
        vertexDescriptor.attributes[8].bufferIndex = 30;
        vertexDescriptor.layouts[30].stride = 24;

        MTLRenderPipelineDescriptor* descriptor = [MTLRenderPipelineDescriptor new];
        descriptor.vertexFunction = Metal::getShaderFunction(mLibrary, "guiVertex");
        descriptor.fragmentFunction = Metal::getShaderFunction(mLibrary, "guiFragment");
        descriptor.vertexDescriptor = vertexDescriptor;
        descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        descriptor.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        NSError* error = nil;
        EXPECT_NE([mDevice newRenderPipelineStateWithDescriptor:descriptor error:&error], nil)
            << (error != nil ? error.localizedDescription.UTF8String : "");
    }
}
