#ifndef OPENMW_COMPONENTS_METAL_SHADERLIBRARY_H
#define OPENMW_COMPONENTS_METAL_SHADERLIBRARY_H

#import <Metal/Metal.h>

#include <filesystem>

namespace Metal
{
    /// Loads metal/openmw.metallib under the shader directory, which the build compiles from files/shaders/metal.
    id<MTLLibrary> loadShaderLibrary(id<MTLDevice> device, const std::filesystem::path& shaderPath);

    /// Looks up a function, specialized with constantValues if they are given.
    id<MTLFunction> getShaderFunction(
        id<MTLLibrary> library, const char* name, MTLFunctionConstantValues* constantValues = nil);
}

#endif
