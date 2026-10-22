#include "shaderlibrary.hpp"

#include <fstream>
#include <sstream>
#include <stdexcept>

#include <components/shadercross/shadercross.hpp>

namespace Metal
{
    namespace
    {
        std::string readFile(const std::filesystem::path& path)
        {
            std::ifstream stream(path);
            if (!stream)
                throw std::runtime_error("Failed to open " + path.string());
            std::stringstream buffer;
            buffer << stream.rdbuf();
            return buffer.str();
        }
    }

    id<MTLFunction> compileShaderFunction(id<MTLDevice> device, const std::filesystem::path& path, bool remapClipSpace)
    {
        const std::string name = path.filename().string();
        const ShaderCross::MslResult msl
            = ShaderCross::compileGlslToMsl(readFile(path), *ShaderCross::stageFromFileName(name), name, remapClipSpace);
        if (!msl.mSuccess)
            throw std::runtime_error("Failed to translate " + name + " to MSL: " + msl.mLog);

        NSError* error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:[NSString stringWithUTF8String:msl.mSource.c_str()]
                                                      options:nil
                                                        error:&error];
        if (library == nil)
            throw std::runtime_error("Failed to compile MSL for " + name + ": " + error.localizedDescription.UTF8String);

        return [library newFunctionWithName:@"main0"];
    }
}
