#ifndef OPENMW_SHADERS_METAL_SHADERINTERFACE_H
#define OPENMW_SHADERS_METAL_SHADERINTERFACE_H

// Shared by the MSL shaders and components/metal. Keep it valid as both MSL and C++.

#ifdef __METAL_VERSION__
#define METAL_FLOAT4X4 metal::float4x4
#define METAL_FLOAT4 metal::float4
#define METAL_INT4 metal::int4
#else
#include <simd/simd.h>
#define METAL_FLOAT4X4 simd_float4x4
#define METAL_FLOAT4 simd_float4
#define METAL_INT4 simd_int4
#endif

enum MetalFunctionConstant
{
    MetalFunctionConstantAlphaTest = 0,
    MetalFunctionConstantClipPlanes = 1,
};

struct DrawUniforms
{
    METAL_FLOAT4X4 modelViewProjection;
    METAL_FLOAT4X4 modelView;
    METAL_FLOAT4X4 diffuseTexMatrix;
    METAL_FLOAT4X4 blendMapTexMatrix;
    METAL_FLOAT4 materialDiffuse;
    METAL_FLOAT4 materialAmbient;
    METAL_FLOAT4 materialEmission;
    // x: emissive multiplier
    METAL_FLOAT4 materialParams;
    METAL_FLOAT4 sunDirection;
    METAL_FLOAT4 sunDiffuse;
    METAL_FLOAT4 sunAmbient;
    METAL_FLOAT4 fogColor;
    // x: fog start, y: fog end
    METAL_FLOAT4 fogRange;
    // x: reference value, y: comparison, as an offset from GL_NEVER
    METAL_FLOAT4 alphaTest;
    // The sky shader's diffuseColor uniform
    METAL_FLOAT4 skyColor;
    // x: sky pass, y: opacity
    METAL_FLOAT4 skyParams;
    METAL_FLOAT4 moonBlend;
    METAL_FLOAT4 atmosphereFade;
    // Eye-space clip planes; zero when unused
    METAL_FLOAT4 portalExitPlane;
    METAL_FLOAT4 portalBodyPlane;
    // x: SceneUtil::VertexColorModes, y: lighting, z: diffuse texture, w: fog
    METAL_INT4 flags;
    // x: blend map, y: sky, z: terrain composite map pass, w: portal surface
    METAL_INT4 flags2;
};

#undef METAL_FLOAT4X4
#undef METAL_FLOAT4
#undef METAL_INT4

#endif
