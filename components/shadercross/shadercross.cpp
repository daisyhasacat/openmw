#include "shadercross.hpp"

#include <limits>
#include <map>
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

        UniformMember::Type toMemberType(const spirv_cross::SPIRType& type)
        {
            switch (type.basetype)
            {
                case spirv_cross::SPIRType::Float:
                    return UniformMember::Type::Float;
                case spirv_cross::SPIRType::Int:
                    return UniformMember::Type::Int;
                case spirv_cross::SPIRType::UInt:
                    return UniformMember::Type::UInt;
                case spirv_cross::SPIRType::Boolean:
                    return UniformMember::Type::Bool;
                default:
                    return UniformMember::Type::Other;
            }
        }

        TextureBinding::Dimension toDimension(spv::Dim dim)
        {
            switch (dim)
            {
                case spv::Dim1D:
                    return TextureBinding::Dimension::Texture1D;
                case spv::Dim2D:
                    return TextureBinding::Dimension::Texture2D;
                case spv::Dim3D:
                    return TextureBinding::Dimension::Texture3D;
                case spv::DimCube:
                    return TextureBinding::Dimension::Cube;
                default:
                    return TextureBinding::Dimension::Other;
            }
        }

        void reflect(spirv_cross::CompilerMSL& compiler, MslResult& result)
        {
            const spirv_cross::ShaderResources resources = compiler.get_shader_resources();
            // SPIRV-Cross leaves no MSL binding for declarations it did not emit.
            constexpr auto unbound = std::numeric_limits<std::uint32_t>::max();

            for (const spirv_cross::Resource& resource : resources.uniform_buffers)
            {
                const auto binding = compiler.get_automatic_msl_resource_binding(resource.id);
                if (binding == unbound)
                    continue;

                const spirv_cross::SPIRType& type = compiler.get_type(resource.base_type_id);
                UniformBlock block;
                block.mName = compiler.get_name(resource.base_type_id);
                block.mBuffer = binding;
                block.mSize = static_cast<std::uint32_t>(compiler.get_declared_struct_size(type));
                for (std::uint32_t i = 0; i < type.member_types.size(); ++i)
                {
                    const spirv_cross::SPIRType& memberType = compiler.get_type(type.member_types[i]);
                    UniformMember member;
                    member.mName = compiler.get_member_name(resource.base_type_id, i);
                    member.mType = toMemberType(memberType);
                    member.mOffset = compiler.type_struct_member_offset(type, i);
                    member.mVectorSize = memberType.vecsize;
                    member.mColumns = memberType.columns;
                    if (!memberType.array.empty())
                    {
                        member.mArraySize = memberType.array.front();
                        member.mArrayStride = compiler.type_struct_member_array_stride(type, i);
                    }
                    if (memberType.columns > 1)
                        member.mMatrixStride = compiler.type_struct_member_matrix_stride(type, i);
                    block.mMembers.push_back(std::move(member));
                }
                result.mUniformBlocks.push_back(std::move(block));
            }

            for (const spirv_cross::Resource& resource : resources.sampled_images)
            {
                const auto binding = compiler.get_automatic_msl_resource_binding(resource.id);
                const auto sampler = compiler.get_automatic_msl_resource_binding_secondary(resource.id);
                if (binding == unbound || sampler == unbound)
                    continue;

                const spirv_cross::SPIRType& type = compiler.get_type(resource.type_id);
                TextureBinding texture;
                texture.mName = resource.name;
                texture.mTexture = binding;
                texture.mSampler = sampler;
                texture.mDimension = toDimension(type.image.dim);
                texture.mArrayed = type.image.arrayed;
                result.mTextures.push_back(std::move(texture));
            }

            for (const spirv_cross::Resource& resource : resources.stage_inputs)
            {
                StageInput input;
                input.mName = resource.name;
                input.mLocation = compiler.get_decoration(resource.id, spv::DecorationLocation);
                result.mInputs.push_back(std::move(input));
            }

            const auto entryPoints = compiler.get_entry_points_and_stages();
            if (!entryPoints.empty())
                result.mEntryPoint = compiler.get_cleansed_entry_point_name(
                    entryPoints.front().name, entryPoints.front().execution_model);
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

    namespace
    {
        constexpr auto sMessages = static_cast<EShMessages>(EShMsgSpvRules | EShMsgVulkanRules);

        struct ShaderSource
        {
            Stage mStage;
            std::string_view mSource;
            std::string mName;
        };

        // Compiles the stages as one program, so that inputs and outputs, uniforms and textures are mapped
        // consistently across them. Returns one SPIR-V module per stage, or the log on failure.
        std::vector<SpirvResult> compileStages(const std::vector<ShaderSource>& sources)
        {
            initializeGlslang();

            std::vector<std::unique_ptr<glslang::TShader>> shaders;
            glslang::TProgram program;
            const auto fail = [&](std::string log) {
                SpirvResult failure;
                failure.mLog = std::move(log);
                return std::vector<SpirvResult>{ std::move(failure) };
            };
            for (const ShaderSource& source : sources)
            {
                const EShLanguage language = toGlslang(source.mStage);
                const char* text = source.mSource.data();
                const int length = static_cast<int>(source.mSource.size());
                const char* names = source.mName.c_str();

                auto& shader = shaders.emplace_back(std::make_unique<glslang::TShader>(language));
                shader->setStringsWithLengthsAndNames(&text, &length, &names, 1);
                shader->setEnvInput(glslang::EShSourceGlsl, language, glslang::EShClientVulkan, 100);
                shader->setEnvClient(glslang::EShClientVulkan, glslang::EShTargetVulkan_1_1);
                shader->setEnvTarget(glslang::EShTargetSpv, glslang::EShTargetSpv_1_3);
                shader->setEnvInputVulkanRulesRelaxed();
                shader->setGlobalUniformBlockName("DefaultUniforms");
                shader->setGlobalUniformSet(sLooseUniformSet);
                shader->setGlobalUniformBinding(sLooseUniformBinding);
                shader->setAutoMapBindings(true);
                shader->setAutoMapLocations(true);

                if (!shader->parse(GetDefaultResources(), 110, false, sMessages))
                    return fail(std::string(shader->getInfoLog()) + shader->getInfoDebugLog());
                program.addShader(shader.get());
            }

            if (!program.link(sMessages) || !program.mapIO())
                return fail(std::string(program.getInfoLog()) + program.getInfoDebugLog());

            std::vector<SpirvResult> results;
            for (const ShaderSource& source : sources)
            {
                SpirvResult& result = results.emplace_back();
                spv::SpvBuildLogger logger;
                glslang::SpvOptions options;
                glslang::GlslangToSpv(
                    *program.getIntermediate(toGlslang(source.mStage)), result.mSpirv, &logger, &options);
                result.mLog = logger.getAllMessages();
                result.mSuccess = !result.mSpirv.empty();
            }
            return results;
        }
    }

    SpirvResult compileGlslToSpirv(std::string_view source, Stage stage, std::string_view name)
    {
        std::vector<SpirvResult> results
            = compileStages({ { stage, source, std::string(name.empty() ? std::string_view("<source>") : name) } });
        return std::move(results.front());
    }

    namespace
    {
        using Locations = std::map<std::string, std::uint32_t, std::less<>>;

        // inputLocations, when given, relocates the stage's inputs by name, so they match the previous stage's outputs.
        // outputLocations, when given, receives the stage's output locations by name.
        MslResult translate(std::span<const std::uint32_t> spirv, const MslOptions& options,
            const Locations* inputLocations, Locations* outputLocations)
        {
            MslResult result;
            try
            {
                spirv_cross::CompilerMSL compiler(spirv.data(), spirv.size());

                if (inputLocations != nullptr || outputLocations != nullptr)
                {
                    const spirv_cross::ShaderResources resources = compiler.get_shader_resources();
                    if (inputLocations != nullptr)
                        for (const spirv_cross::Resource& input : resources.stage_inputs)
                            if (const auto found = inputLocations->find(input.name); found != inputLocations->end())
                                compiler.set_decoration(input.id, spv::DecorationLocation, found->second);
                    if (outputLocations != nullptr)
                        for (const spirv_cross::Resource& output : resources.stage_outputs)
                            (*outputLocations)[output.name]
                                = compiler.get_decoration(output.id, spv::DecorationLocation);
                }

                spirv_cross::CompilerMSL::Options mslOptions;
                mslOptions.platform = spirv_cross::CompilerMSL::Options::macOS;
                mslOptions.set_msl_version(2, 3);
                compiler.set_msl_options(mslOptions);

                spirv_cross::CompilerGLSL::Options commonOptions = compiler.get_common_options();
                commonOptions.vertex.fixup_clipspace = options.mRemapClipSpace;
                commonOptions.vertex.flip_vert_y = options.mFlipVertexY;
                compiler.set_common_options(commonOptions);

                result.mSource = compiler.compile();
                reflect(compiler, result);
                result.mSuccess = true;
            }
            catch (const spirv_cross::CompilerError& e)
            {
                result.mLog = e.what();
            }
            return result;
        }
    }

    MslResult compileSpirvToMsl(std::span<const std::uint32_t> spirv, const MslOptions& options)
    {
        return translate(spirv, options, nullptr, nullptr);
    }

    MslProgram compileGlslProgramToMsl(std::string_view vertexSource, std::string_view fragmentSource,
        std::string_view name, const MslOptions& options)
    {
        const std::string baseName(name.empty() ? std::string_view("<source>") : name);
        std::vector<SpirvResult> spirv = compileStages({ { Stage::Vertex, vertexSource, baseName + ".vert" },
            { Stage::Fragment, fragmentSource, baseName + ".frag" } });

        MslProgram program;
        if (spirv.size() != 2)
        {
            program.mVertex.mLog = program.mFragment.mLog = std::move(spirv.front().mLog);
            return program;
        }
        if (!spirv[0].mSuccess || !spirv[1].mSuccess)
        {
            program.mVertex.mLog = std::move(spirv[0].mLog);
            program.mFragment.mLog = std::move(spirv[1].mLog);
            return program;
        }
        // Linking only matches the locations of varyings declared in both stages, and declarations the stages share
        // (such as a header declaring the fragment output for both) shift the vertex outputs, so the fragment inputs
        // take the vertex outputs' locations by name.
        Locations vertexOutputs;
        program.mVertex = translate(spirv[0].mSpirv, options, nullptr, &vertexOutputs);
        program.mFragment = translate(spirv[1].mSpirv, {}, &vertexOutputs, nullptr);
        return program;
    }

    MslResult compileGlslToMsl(std::string_view source, Stage stage, std::string_view name, const MslOptions& options)
    {
        SpirvResult spirv = compileGlslToSpirv(source, stage, name);
        if (!spirv.mSuccess)
        {
            MslResult result;
            result.mLog = std::move(spirv.mLog);
            return result;
        }
        return compileSpirvToMsl(spirv.mSpirv, options);
    }
}
