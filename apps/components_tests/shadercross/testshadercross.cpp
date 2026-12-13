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
        const MslResult result
            = compileGlslToMsl(source, Stage::Vertex, "native-depth.vert", { .mRemapClipSpace = false });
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

    INSTANTIATE_TEST_SUITE_P(CoreShaders, ShaderCrossCoreShaderTest, Values("core/gui.vert", "core/gui.frag"));

    TEST(ShaderCrossCompileTest, should_flip_vertex_y_when_asked)
    {
        const std::string source = R"(#version 330
in vec4 position;
void main()
{
    gl_Position = position;
}
)";
        const MslResult result = compileGlslToMsl(source, Stage::Vertex, "flip.vert", { .mFlipVertexY = true });
        ASSERT_TRUE(result.mSuccess) << result.mLog;
        EXPECT_THAT(result.mSource, HasSubstr("out.gl_Position.y = -(out.gl_Position.y)"));
    }

    TEST(ShaderCrossReflectionTest, should_report_blocks_textures_and_inputs)
    {
        const std::string source = R"(#version 330
struct Data
{
    mat4 projection;
    float time;
};
layout(std140) uniform _data { Data omw; };
layout(std140) uniform UnusedData { vec4 unusedColor; };
uniform float strength;
uniform vec4 lights[3];
uniform mat4 transform;
uniform sampler2D lastShader;
uniform sampler3D lut;
uniform sampler2D unusedTexture;
in vec2 uv;
out vec4 color;
void main()
{
    color = texture(lastShader, uv) * strength * lights[2] * transform[1] + texture(lut, vec3(uv, omw.time));
}
)";
        const MslResult result = compileGlslToMsl(source, Stage::Fragment, "reflect.frag");
        ASSERT_TRUE(result.mSuccess) << result.mLog;
        EXPECT_EQ(result.mEntryPoint, "main0");

        ASSERT_EQ(result.mUniformBlocks.size(), 2u);
        const auto findBlock = [&](std::string_view name) {
            for (const UniformBlock& block : result.mUniformBlocks)
                if (block.mName == name)
                    return &block;
            return static_cast<const UniformBlock*>(nullptr);
        };
        const UniformBlock* data = findBlock("_data");
        ASSERT_NE(data, nullptr);
        // The declared size leaves out std140's trailing padding.
        EXPECT_EQ(data->mSize, 68u);
        const UniformBlock* loose = findBlock("DefaultUniforms");
        ASSERT_NE(loose, nullptr);
        EXPECT_NE(loose->mBuffer, data->mBuffer);

        const auto findMember = [&](std::string_view name) {
            for (const UniformMember& member : loose->mMembers)
                if (member.mName == name)
                    return &member;
            return static_cast<const UniformMember*>(nullptr);
        };
        const UniformMember* lights = findMember("lights");
        ASSERT_NE(lights, nullptr);
        EXPECT_EQ(lights->mType, UniformMember::Type::Float);
        EXPECT_EQ(lights->mVectorSize, 4u);
        EXPECT_EQ(lights->mArraySize, 3u);
        EXPECT_EQ(lights->mArrayStride, 16u);
        const UniformMember* transform = findMember("transform");
        ASSERT_NE(transform, nullptr);
        EXPECT_EQ(transform->mColumns, 4u);
        EXPECT_EQ(transform->mMatrixStride, 16u);
        EXPECT_EQ(transform->mOffset % 16, 0u);

        ASSERT_EQ(result.mTextures.size(), 2u);
        for (const TextureBinding& texture : result.mTextures)
            EXPECT_EQ(texture.mDimension,
                texture.mName == "lut" ? TextureBinding::Dimension::Texture3D : TextureBinding::Dimension::Texture2D);
        EXPECT_NE(result.mTextures[0].mTexture, result.mTextures[1].mTexture);

        ASSERT_EQ(result.mInputs.size(), 1u);
        EXPECT_EQ(result.mInputs[0].mName, "uv");
    }
}
