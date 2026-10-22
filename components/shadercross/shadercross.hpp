#ifndef OPENMW_COMPONENTS_SHADERCROSS_SHADERCROSS_H
#define OPENMW_COMPONENTS_SHADERCROSS_SHADERCROSS_H

#include <cstdint>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <vector>

/// Offline-style shader translation for renderers that do not consume GLSL directly.
/// GLSL is compiled to SPIR-V with glslang, and SPIR-V is translated to the Metal Shading Language with SPIRV-Cross.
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

    struct MslResult
    {
        bool mSuccess = false;
        std::string mLog;
        std::string mSource;
    };

    /// Compiles GLSL to SPIR-V. The source must already be preprocessed by Shader::ShaderManager, so it contains no
    /// @defines or #includes. Uniforms declared outside a block are gathered into a uniform block bound at set 1,
    /// binding 0, and locations and bindings the source leaves out are assigned automatically, so desktop GLSL
    /// (#version 330 and later) compiles without Vulkan-specific layout qualifiers.
    SpirvResult compileGlslToSpirv(std::string_view source, Stage stage, std::string_view name = {});

    /// Translates SPIR-V to MSL for macOS. Shaders are written against OpenGL conventions, so vertex shaders have
    /// their clip space depth remapped from [-w, w] to Metal's [0, w], unless remapClipSpace is false.
    /// Disable remapping when the caller supplies a projection that already produces Metal clip depth.
    MslResult compileSpirvToMsl(std::span<const std::uint32_t> spirv, bool remapClipSpace = true);

    MslResult compileGlslToMsl(
        std::string_view source, Stage stage, std::string_view name = {}, bool remapClipSpace = true);
}

#endif
