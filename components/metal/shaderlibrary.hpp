#ifndef OPENMW_COMPONENTS_METAL_SHADERLIBRARY_H
#define OPENMW_COMPONENTS_METAL_SHADERLIBRARY_H

#import <Metal/Metal.h>

#include <filesystem>

namespace Metal
{
    /// Translates a GLSL file under resources/shaders to MSL and compiles it. The stage comes from the extension.
    id<MTLFunction> compileShaderFunction(id<MTLDevice> device, const std::filesystem::path& path);
}

#endif
