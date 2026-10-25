#ifndef OPENMW_COMPONENTS_SHADERCROSS_SHADERCROSS_H
#define OPENMW_COMPONENTS_SHADERCROSS_SHADERCROSS_H

#include <cstdint>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <vector>

/// Runtime shader translation for renderers that do not consume GLSL directly, used by the Metal renderer for
/// post-processing techniques, whose GLSL comes from users. GLSL is compiled to SPIR-V with glslang, and SPIR-V is
/// translated to the Metal Shading Language with SPIRV-Cross.
namespace ShaderCross
{
    enum class Stage
    {
        Vertex,
        Fragment,
        Compute,
    };

    /// Maps the extensions used under files/shaders (.vert, .frag, .comp) to a stage.
    std::optional<Stage> stageFromFileName(std::string_view fileName);

    struct SpirvResult
    {
        bool mSuccess = false;
        std::string mLog;
        std::vector<std::uint32_t> mSpirv;
    };

    /// A member of a uniform block as laid out in the translated shader.
    struct UniformMember
    {
        enum class Type
        {
            Float,
            Int,
            UInt,
            Bool,
            // Structs and anything else the caller fills as raw bytes
            Other,
        };

        std::string mName;
        Type mType = Type::Other;
        std::uint32_t mOffset = 0;
        std::uint32_t mVectorSize = 1;
        std::uint32_t mColumns = 1;
        // 1 unless the member is an array
        std::uint32_t mArraySize = 1;
        std::uint32_t mArrayStride = 0;
        std::uint32_t mMatrixStride = 0;
    };

    struct UniformBlock
    {
        // The block's type name: the declared block name, or DefaultUniforms for gathered loose uniforms
        std::string mName;
        // The MSL buffer index
        std::uint32_t mBuffer = 0;
        std::uint32_t mSize = 0;
        std::vector<UniformMember> mMembers;
    };

    struct TextureBinding
    {
        enum class Dimension
        {
            Texture1D,
            Texture2D,
            Texture3D,
            Cube,
            Other,
        };

        std::string mName;
        // MSL texture and sampler indices
        std::uint32_t mTexture = 0;
        std::uint32_t mSampler = 0;
        Dimension mDimension = Dimension::Texture2D;
        bool mArrayed = false;
    };

    struct StageInput
    {
        std::string mName;
        // The MSL attribute index
        std::uint32_t mLocation = 0;
    };

    struct MslOptions
    {
        // Shaders are written against OpenGL conventions, so vertex shaders have their clip space depth remapped from
        // [-w, w] to Metal's [0, w]. Disable it when the caller's projection already produces Metal clip depth.
        bool mRemapClipSpace = true;
        // Negate the vertex shader's clip space y.
        bool mFlipVertexY = false;
    };

    struct MslResult
    {
        bool mSuccess = false;
        std::string mLog;
        std::string mSource;
        std::string mEntryPoint;
        std::vector<UniformBlock> mUniformBlocks;
        std::vector<TextureBinding> mTextures;
        std::vector<StageInput> mInputs;
    };

    /// Compiles GLSL to SPIR-V. The source must contain no @defines or #includes left to resolve. Uniforms declared
    /// outside a block are gathered into a uniform block named DefaultUniforms, and locations and bindings the source
    /// leaves out are assigned automatically, so desktop GLSL (#version 330 and later) compiles without
    /// Vulkan-specific layout qualifiers.
    SpirvResult compileGlslToSpirv(std::string_view source, Stage stage, std::string_view name = {});

    /// Translates SPIR-V to MSL for macOS, and reports the resources the caller binds.
    MslResult compileSpirvToMsl(std::span<const std::uint32_t> spirv, const MslOptions& options = {});

    MslResult compileGlslToMsl(
        std::string_view source, Stage stage, std::string_view name = {}, const MslOptions& options = {});

    struct MslProgram
    {
        MslResult mVertex;
        MslResult mFragment;
    };

    /// Compiles and links a vertex and fragment shader together, so their inputs and outputs get matching locations,
    /// and translates each stage. options apply to the vertex stage.
    MslProgram compileGlslProgramToMsl(std::string_view vertexSource, std::string_view fragmentSource,
        std::string_view name = {}, const MslOptions& options = {});
}

#endif
