#include <components/shadercross/shadercross.hpp>

#include <filesystem>
#include <fstream>
#include <sstream>

#include <gmock/gmock.h>
#include <gtest/gtest.h>

namespace
{
    using namespace testing;
    using namespace ShaderCross;

    std::string readShader(std::string_view relativePath)
    {
        const std::filesystem::path path
            = std::filesystem::path(OPENMW_PROJECT_SOURCE_DIR) / "files" / "shaders" / relativePath;
        std::ifstream stream(path);
        if (!stream)
            throw std::runtime_error("Failed to open " + path.string());
        std::stringstream buffer;
        buffer << stream.rdbuf();
        return buffer.str();
    }

    TEST(ShaderCrossStageFromFileNameTest, should_map_known_extensions)
    {
        EXPECT_EQ(stageFromFileName("objects.vert"), Stage::Vertex);
        EXPECT_EQ(stageFromFileName("core/gui.frag"), Stage::Fragment);
        EXPECT_EQ(stageFromFileName("core/lighting/cull.comp"), Stage::Compute);
    }

    TEST(ShaderCrossStageFromFileNameTest, should_reject_unknown_extensions)
    {
        EXPECT_EQ(stageFromFileName("lib/core/vertex.glsl"), std::nullopt);
        EXPECT_EQ(stageFromFileName("noextension"), std::nullopt);
    }

    TEST(ShaderCrossCompileTest, should_gather_loose_uniforms_into_a_block)
    {
        const std::string source = R"(#version 330
uniform mat4 transform;
uniform vec4 tint;
in vec3 position;
out vec4 color;
void main()
{
    gl_Position = transform * vec4(position, 1.0);
    color = tint;
}
)";
        const MslResult result = compileGlslToMsl(source, Stage::Vertex, "loose.vert");
        ASSERT_TRUE(result.mSuccess) << result.mLog;
        EXPECT_THAT(result.mSource, HasSubstr("struct DefaultUniforms"));
        EXPECT_THAT(result.mSource, HasSubstr("vertex main0_out main0("));
    }

    TEST(ShaderCrossCompileTest, should_remap_clip_space_depth)
    {
        const std::string source = R"(#version 330
in vec4 position;
void main()
{
    gl_Position = position;
}
)";
        const MslResult result = compileGlslToMsl(source, Stage::Vertex);
        ASSERT_TRUE(result.mSuccess) << result.mLog;
        EXPECT_THAT(result.mSource, HasSubstr("out.gl_Position.z = (out.gl_Position.z + out.gl_Position.w) * 0.5"));
    }

    TEST(ShaderCrossCompileTest, should_preserve_native_metal_clip_space_depth)
    {
        const std::string source = R"(#version 330
in vec4 position;
void main()
{
    gl_Position = position;
}
)";
        const MslResult result = compileGlslToMsl(source, Stage::Vertex, "native-depth.vert", false);
        ASSERT_TRUE(result.mSuccess) << result.mLog;
        EXPECT_THAT(result.mSource, Not(HasSubstr("out.gl_Position.z =")));
    }

    TEST(ShaderCrossCompileTest, should_report_errors_with_shader_name)
    {
        const std::string source = "#version 330\nvoid main() { undefinedFunction(); }\n";
        const SpirvResult result = compileGlslToSpirv(source, Stage::Fragment, "broken.frag");
        EXPECT_FALSE(result.mSuccess);
        EXPECT_TRUE(result.mSpirv.empty());
        EXPECT_THAT(result.mLog, HasSubstr("broken.frag"));
        EXPECT_THAT(result.mLog, HasSubstr("undefinedFunction"));
    }

    TEST(ShaderCrossCompileTest, should_not_accept_compatibility_profile_builtins)
    {
        // The compatibility shaders rely on fixed-function inputs, which have no SPIR-V equivalent.
        // They have to be ported to explicit inputs before a non-GL backend can use them.
        const MslResult result = compileGlslToMsl(readShader("compatibility/gui.vert"), Stage::Vertex, "gui.vert");
        EXPECT_FALSE(result.mSuccess);
    }

    struct ShaderCrossCoreShaderTest : TestWithParam<std::string_view>
    {
    };

    TEST_P(ShaderCrossCoreShaderTest, should_compile_to_msl)
    {
        const std::string_view name = GetParam();
        const std::optional<Stage> stage = stageFromFileName(name);
        ASSERT_TRUE(stage.has_value());

        const MslResult result = compileGlslToMsl(readShader(name), *stage, name);
        ASSERT_TRUE(result.mSuccess) << result.mLog;
        EXPECT_THAT(result.mSource, HasSubstr("#include <metal_stdlib>"));
    }

    INSTANTIATE_TEST_SUITE_P(CoreShaders, ShaderCrossCoreShaderTest, Values("core/gui.vert", "core/gui.frag", "metal/world.vert", "metal/world.frag"));
}
