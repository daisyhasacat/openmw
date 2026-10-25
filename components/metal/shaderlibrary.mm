#include "shaderlibrary.hpp"

#include <stdexcept>
#include <string>

namespace Metal
{
    id<MTLLibrary> loadShaderLibrary(id<MTLDevice> device, const std::filesystem::path& shaderPath)
    {
        const std::filesystem::path path = shaderPath / "metal" / "openmw.metallib";
        NSURL* url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path.string().c_str()]];

        NSError* error = nil;
        id<MTLLibrary> library = [device newLibraryWithURL:url error:&error];
        if (library == nil)
            throw std::runtime_error(
                "Failed to load Metal shader library " + path.string() + ": " + error.localizedDescription.UTF8String);
        return library;
    }

    id<MTLFunction> getShaderFunction(id<MTLLibrary> library, const char* name, MTLFunctionConstantValues* constantValues)
    {
        NSString* functionName = [NSString stringWithUTF8String:name];
        NSError* error = nil;
        id<MTLFunction> function = constantValues != nil
            ? [library newFunctionWithName:functionName constantValues:constantValues error:&error]
            : [library newFunctionWithName:functionName];
        if (function == nil)
            throw std::runtime_error(std::string("Failed to get Metal shader function ") + name
                + (error != nil ? std::string(": ") + error.localizedDescription.UTF8String : std::string()));
        return function;
    }
}
