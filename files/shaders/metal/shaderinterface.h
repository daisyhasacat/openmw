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

// The world shaders are specialized per pipeline with these function constants rather than branching on uniforms.
enum MetalFunctionConstant
{
    // bool: the draw has an alpha test, so its fragments may be discarded
    MetalFunctionConstantAlphaTest = 0,
    // bool: the draw is clipped by portal planes, so its fragments may be discarded
    MetalFunctionConstantClipPlanes = 1,
    // int: a MetalShaderMode
    MetalFunctionConstantShaderMode = 2,
    // bool: the draw is lit by the sun
    MetalFunctionConstantLit = 3,
    // bool: the draw is also lit by the clustered point lights; implies MetalFunctionConstantLit
    MetalFunctionConstantPointLights = 4,
};

enum MetalShaderMode
{
    MetalShaderModeSurface = 0,
    MetalShaderModeSky = 1,
    // A portal opening, showing the view rendered behind it
    MetalShaderModePortal = 2,
};

// Buffer indices of the world fragment shader's clustered lighting resources.
enum MetalLightBuffer
{
    MetalLightBufferClusterUniforms = 1,
    // MetalPointLight[], in view space
    MetalLightBufferPointLights = 2,
    // Per cluster: offset into the index list and light count
    MetalLightBufferGrid = 3,
    // Indices into the point lights, grouped by cluster
    MetalLightBufferIndices = 4,
};

// Matches SceneUtil::PointLight.
struct MetalPointLight
{
    METAL_FLOAT4 position;
    METAL_FLOAT4 diffuse;
    METAL_FLOAT4 ambient;
    METAL_FLOAT4 specular;
    float constantAttenuation;
    float linearAttenuation;
    float quadraticAttenuation;
    float radius;
};

// The view frustum is split into gridSize.x by gridSize.y screen tiles and gridSize.z depth slices, spaced
// logarithmically between near and far.
struct ClusterUniforms
{
    // x: near, y: far, z: gridSize.z / log(far / near)
    METAL_FLOAT4 depthParams;
    // xyz: grid size
    METAL_INT4 gridSize;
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
    // x: emissive multiplier, y: point size in pixels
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
    // x: SceneUtil::VertexColorModes, y: unused, z: diffuse texture, w: fog
    METAL_INT4 flags;
    // x: blend map, y: unused, z: terrain composite map pass, w: unused
    METAL_INT4 flags2;
};

#undef METAL_FLOAT4X4
#undef METAL_FLOAT4
#undef METAL_INT4

#endif
