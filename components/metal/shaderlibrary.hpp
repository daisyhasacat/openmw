#ifndef OPENMW_COMPONENTS_METAL_SHADERLIBRARY_H
#define OPENMW_COMPONENTS_METAL_SHADERLIBRARY_H

#import <Metal/Metal.h>

#include <filesystem>

namespace Metal
{
    /// Translates a GLSL file under resources/shaders to MSL and compiles it. The stage comes from the extension.
    /// Disable remapClipSpace if the shader already produces Metal clip depth in [0, w].
    id<MTLFunction> compileShaderFunction(
        id<MTLDevice> device, const std::filesystem::path& path, bool remapClipSpace = true);
}

#endif
