#include <components/metal/shaderlibrary.hpp>

#include <shaderinterface.h>

#include <gtest/gtest.h>

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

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

        void expectWorldPipeline(const WorldVariant& variant)
        {
            MTLFunctionConstantValues* constants = [MTLFunctionConstantValues new];
            [constants setConstantValue:&variant.mAlphaTest type:MTLDataTypeBool atIndex:MetalFunctionConstantAlphaTest];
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
            const MTLVertexFormat formats[] = { MTLVertexFormatFloat3, MTLVertexFormatFloat3, MTLVertexFormatFloat4,
                MTLVertexFormatFloat2, MTLVertexFormatFloat2, MTLVertexFormatFloat2, MTLVertexFormatFloat2,
                MTLVertexFormatFloat4 };
            const unsigned strides[] = { 12, 12, 16, 8, 8, 8, 8, 16 };
            const bool present[] = { true, true, true, true, true, variant.mUVChannels > 2, variant.mUVChannels > 3,
                (variant.mMaps & MetalMapNormal) != 0 };
            for (NSUInteger i = 0; i < 8; ++i)
            {
                if (!present[i])
                    continue;
                vertexDescriptor.attributes[i].format = formats[i];
                vertexDescriptor.attributes[i].bufferIndex = 30 - i;
                vertexDescriptor.layouts[30 - i].stride = strides[i];
            }

            MTLRenderPipelineDescriptor* descriptor = [MTLRenderPipelineDescriptor new];
            descriptor.vertexFunction = Metal::getShaderFunction(
                mLibrary, variant.mPoints ? "worldPointVertex" : "worldVertex", constants);
            // As SceneRenderer: shadow casters without an alpha test have no fragment function.
            if (variant.mShaderMode == MetalShaderModeShadowCast)
                descriptor.fragmentFunction = variant.mAlphaTest
                    ? Metal::getShaderFunction(mLibrary, "shadowCastFragment", constants)
                    : nil;
            else
                descriptor.fragmentFunction = Metal::getShaderFunction(mLibrary, "worldFragment", constants);
            descriptor.vertexDescriptor = vertexDescriptor;
            if (!variant.mDepthOnly)
                descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            if (variant.mNormalsOutput)
                descriptor.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA16Float;
            descriptor.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;

            NSError* error = nil;
            id<MTLRenderPipelineState> pipeline = [mDevice newRenderPipelineStateWithDescriptor:descriptor
                                                                                          error:&error];
            EXPECT_NE(pipeline, nil) << "maps " << variant.mMaps << ", mode " << variant.mShaderMode << ", channels "
                                     << variant.mUVChannels << ": "
                                     << (error != nil ? error.localizedDescription.UTF8String : "");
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
        const MTLVertexFormat formats[]
            = { MTLVertexFormatFloat3, MTLVertexFormatFloat3, MTLVertexFormatFloat4, MTLVertexFormatFloat2,
                  MTLVertexFormatFloat2 };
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
