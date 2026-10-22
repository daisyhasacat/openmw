#include "shadercross.hpp"

#include <mutex>

#include <SPIRV/GlslangToSpv.h>
#include <glslang/Public/ResourceLimits.h>
#include <glslang/Public/ShaderLang.h>

#include <spirv_msl.hpp>

namespace ShaderCross
{
    namespace
    {
        constexpr unsigned sLooseUniformSet = 1;
        constexpr unsigned sLooseUniformBinding = 0;

        EShLanguage toGlslang(Stage stage)
        {
            switch (stage)
            {
                case Stage::Vertex:
                    return EShLangVertex;
                case Stage::Fragment:
                    return EShLangFragment;
                case Stage::Compute:
                    return EShLangCompute;
            }
            throw std::logic_error("Unknown shader stage");
        }

        void initializeGlslang()
        {
            // glslang keeps process-wide symbol tables; they live until exit.
            static std::once_flag flag;
            std::call_once(flag, [] { glslang::InitializeProcess(); });
        }
    }

    std::optional<Stage> stageFromFileName(std::string_view fileName)
    {
        const std::size_t dot = fileName.rfind('.');
        if (dot == std::string_view::npos)
            return std::nullopt;

        const std::string_view extension = fileName.substr(dot + 1);
        if (extension == "vert")
            return Stage::Vertex;
        if (extension == "frag")
            return Stage::Fragment;
        if (extension == "comp")
            return Stage::Compute;
        return std::nullopt;
    }

    SpirvResult compileGlslToSpirv(std::string_view source, Stage stage, std::string_view name)
    {
        initializeGlslang();

        SpirvResult result;
        const EShLanguage language = toGlslang(stage);

        const std::string nameString(name.empty() ? std::string_view("<source>") : name);
        const char* text = source.data();
        const int length = static_cast<int>(source.size());
        const char* names = nameString.c_str();

        glslang::TShader shader(language);
        shader.setStringsWithLengthsAndNames(&text, &length, &names, 1);
        shader.setEnvInput(glslang::EShSourceGlsl, language, glslang::EShClientVulkan, 100);
        shader.setEnvClient(glslang::EShClientVulkan, glslang::EShTargetVulkan_1_1);
        shader.setEnvTarget(glslang::EShTargetSpv, glslang::EShTargetSpv_1_3);
        shader.setEnvInputVulkanRulesRelaxed();
        shader.setGlobalUniformBlockName("DefaultUniforms");
        shader.setGlobalUniformSet(sLooseUniformSet);
        shader.setGlobalUniformBinding(sLooseUniformBinding);
        shader.setAutoMapBindings(true);
        shader.setAutoMapLocations(true);

        const auto messages = static_cast<EShMessages>(EShMsgSpvRules | EShMsgVulkanRules);

        if (!shader.parse(GetDefaultResources(), 110, false, messages))
        {
            result.mLog = std::string(shader.getInfoLog()) + shader.getInfoDebugLog();
            return result;
        }

        glslang::TProgram program;
        program.addShader(&shader);
        if (!program.link(messages) || !program.mapIO())
        {
            result.mLog = std::string(program.getInfoLog()) + program.getInfoDebugLog();
            return result;
        }

        spv::SpvBuildLogger logger;
        glslang::SpvOptions options;
        glslang::GlslangToSpv(*program.getIntermediate(language), result.mSpirv, &logger, &options);

        result.mLog = logger.getAllMessages();
        result.mSuccess = !result.mSpirv.empty();
        return result;
    }

    MslResult compileSpirvToMsl(std::span<const std::uint32_t> spirv, bool remapClipSpace)
    {
        MslResult result;
        try
        {
            spirv_cross::CompilerMSL compiler(spirv.data(), spirv.size());

            spirv_cross::CompilerMSL::Options mslOptions;
            mslOptions.platform = spirv_cross::CompilerMSL::Options::macOS;
            mslOptions.set_msl_version(2, 3);
            compiler.set_msl_options(mslOptions);

            spirv_cross::CompilerGLSL::Options commonOptions = compiler.get_common_options();
            commonOptions.vertex.fixup_clipspace = remapClipSpace;
            compiler.set_common_options(commonOptions);

            result.mSource = compiler.compile();
            result.mSuccess = true;
        }
        catch (const spirv_cross::CompilerError& e)
        {
            result.mLog = e.what();
        }
        return result;
    }

    MslResult compileGlslToMsl(std::string_view source, Stage stage, std::string_view name, bool remapClipSpace)
    {
        SpirvResult spirv = compileGlslToSpirv(source, stage, name);
        if (!spirv.mSuccess)
        {
            MslResult result;
            result.mLog = std::move(spirv.mLog);
            return result;
        }
        return compileSpirvToMsl(spirv.mSpirv, remapClipSpace);
    }
}
