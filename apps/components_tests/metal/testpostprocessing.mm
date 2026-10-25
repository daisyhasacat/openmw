#include <components/fx/pass.hpp>
#include <components/fx/technique.hpp>
#include <components/resource/imagemanager.hpp>
#include <components/shadercross/shadercross.hpp>
#include <components/testing/util.hpp>

#include <osg/Program>
#include <osg/StateSet>

#include <gtest/gtest.h>

#import <Metal/Metal.h>

#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>

namespace
{
    // The techniques shipped in files/data/shaders, translated as the Metal renderer translates them at runtime
    std::string readTechnique(std::string_view name)
    {
        const std::filesystem::path path = std::filesystem::path(OPENMW_PROJECT_SOURCE_DIR) / "files" / "data"
            / "shaders" / (std::string(name) + ".omwfx");
        std::ifstream stream(path);
        std::stringstream buffer;
        buffer << stream.rdbuf();
        return buffer.str();
    }

    struct MetalPostProcessingTest : ::testing::TestWithParam<std::string_view>
    {
    };

    TEST_P(MetalPostProcessingTest, should_translate_and_build_every_pass)
    {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (device == nil)
            GTEST_SKIP() << "No Metal device";

        const std::string name(GetParam());
        TestingOpenMW::VFSTestFile file(readTechnique(name));
        const std::string path = "shaders/" + name + ".omwfx";
        std::unique_ptr<VFS::Manager> vfs
            = TestingOpenMW::createTestVFS({ { VFS::Path::Normalized(path), &file } });
        Resource::ImageManager imageManager(vfs.get(), 0);

        // As the Metal renderer configures the post-processor: uniform blocks and normals are available.
        Fx::Technique technique(*vfs, imageManager, Fx::Technique::makeFileName(name), name, 1920, 1080, true, true);
        ASSERT_TRUE(technique.compile()) << name;
        ASSERT_FALSE(technique.getPasses().empty());

        for (const auto& pass : technique.getPasses())
        {
            osg::ref_ptr<osg::StateSet> stateSet = new osg::StateSet;
            pass->prepareStateSet(stateSet, name);
            const auto* program = static_cast<const osg::Program*>(stateSet->getAttribute(osg::StateAttribute::PROGRAM));
            ASSERT_NE(program, nullptr);

            std::string sources[2];
            for (unsigned i = 0; i < program->getNumShaders(); ++i)
            {
                const osg::Shader* shader = program->getShader(i);
                sources[shader->getType() == osg::Shader::VERTEX ? 0 : 1] = shader->getShaderSource();
            }
            const ShaderCross::MslProgram translated
                = ShaderCross::compileGlslProgramToMsl(sources[0], sources[1], name, { .mFlipVertexY = true });

            id<MTLFunction> functions[2] = { nil, nil };
            for (const bool vertex : { true, false })
            {
                const ShaderCross::MslResult& msl = vertex ? translated.mVertex : translated.mFragment;
                ASSERT_TRUE(msl.mSuccess) << name << ": " << msl.mLog;

                NSError* error = nil;
                id<MTLLibrary> library = [device newLibraryWithSource:[NSString stringWithUTF8String:msl.mSource.c_str()]
                                                              options:nil
                                                                error:&error];
                ASSERT_NE(library, nil) << name << ": " << error.localizedDescription.UTF8String;
                functions[vertex ? 0 : 1]
                    = [library newFunctionWithName:[NSString stringWithUTF8String:msl.mEntryPoint.c_str()]];
            }
            ASSERT_NE(functions[0], nil);
            ASSERT_NE(functions[1], nil);

            MTLVertexDescriptor* vertexDescriptor = [MTLVertexDescriptor vertexDescriptor];
            vertexDescriptor.attributes[0].format = MTLVertexFormatFloat2;
            vertexDescriptor.attributes[0].bufferIndex = 30;
            vertexDescriptor.layouts[30].stride = 8;
            MTLRenderPipelineDescriptor* descriptor = [MTLRenderPipelineDescriptor new];
            descriptor.vertexFunction = functions[0];
            descriptor.fragmentFunction = functions[1];
            descriptor.vertexDescriptor = vertexDescriptor;
            descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            NSError* error = nil;
            EXPECT_NE([device newRenderPipelineStateWithDescriptor:descriptor error:&error], nil)
                << name << ": " << (error != nil ? error.localizedDescription.UTF8String : "");
        }
    }

    INSTANTIATE_TEST_SUITE_P(BundledTechniques, MetalPostProcessingTest,
        ::testing::Values("adjustments", "bloomlinear", "debug", "internal_distortion"));
}
