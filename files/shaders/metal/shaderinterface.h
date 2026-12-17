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

// The first-person bin draws into this slice of window depth nearest the eye, [1 - slice, 1] in reversed depth,
// in front of the scene (OpenGL clears depth for it instead). A portal surface inside the near plane stops below it.
#define METAL_FIRST_PERSON_DEPTH_SLICE (1.0 / 1024.0)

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
    // uint: the MetalMaterialMap bits of the draw's material
    MetalFunctionConstantMaps = 5,
    // int: how many texture coordinate channels (WorldVertexIn texCoord0 to texCoord3) the vertex data provides
    MetalFunctionConstantUVChannels = 6,
    // int: how many sun shadow maps the draw receives, up to MetalMaxShadowMaps
    MetalFunctionConstantShadowMaps = 7,
    // bool: postPrepare also copies the scene's normals
    MetalFunctionConstantPrepareNormals = 8,
    // bool: the world fragment function also writes view-space normals to color attachment 1, for post-processing
    MetalFunctionConstantNormalsOutput = 9,
    // bool: the vertex function skins the vertices with the bone palette at MetalSkinningBuffer
    MetalFunctionConstantSkinned = 10,
};

enum
{
    MetalMaxShadowMaps = 8,
};

// Material textures and options beyond the diffuse map, as for files/shaders/compatibility/objects.frag
enum MetalMaterialMap
{
    MetalMapDark = 1 << 0,
    MetalMapDetail = 1 << 1,
    MetalMapDecal = 1 << 2,
    MetalMapEmissive = 1 << 3,
    MetalMapNormal = 1 << 4,
    MetalMapBump = 1 << 5,
    MetalMapSpecular = 1 << 6,
    MetalMapGloss = 1 << 7,
    MetalMapEnv = 1 << 8,
    // The normal map's alpha is a height for parallax mapping.
    MetalMapNormalHeight = 1 << 9,
    // The normal map only stores x and y.
    MetalMapReconstructNormalZ = 1 << 10,
    // The environment map is added before lighting rather than after.
    MetalMapPreLightEnv = 1 << 11,
};

// The material maps with their own texture coordinates, in MapUniforms order. Map slot i uses texture and sampler
// index MetalTextureFirstMap + i; the environment map's coordinates are generated instead.
enum MetalMapSlot
{
    MetalMapSlotDark = 0,
    MetalMapSlotDetail,
    MetalMapSlotDecal,
    MetalMapSlotEmissive,
    MetalMapSlotNormal,
    MetalMapSlotBump,
    MetalMapSlotSpecular,
    MetalMapSlotGloss,
    MetalNumMapSlots,
};

// Fragment texture and sampler indices
enum MetalTexture
{
    MetalTextureDiffuse = 0,
    // The terrain blend map, the global map's alpha map, or the moon's mask on the sky
    MetalTextureBlendMap = 1,
    MetalTextureFirstMap = 2,
    MetalTextureEnv = MetalTextureFirstMap + MetalNumMapSlots,
    // MetalMaxShadowMaps depth textures, sampled with comparison
    MetalTextureFirstShadowMap = MetalTextureEnv + 1,
};

// Further buffer indices: MapUniforms for the vertex function, MaterialUniforms for the fragment function
enum MetalMaterialBuffer
{
    MetalMaterialBufferMaps = 1,
    MetalMaterialBufferMaterial = 5,
    // ShadowUniforms for the fragment function
    MetalShadowBuffer = 6,
    // The bone palette for skinned vertex functions, float4x4s: [0] the transform applied after blending the bones,
    // [1 + i] bone i (see SceneUtil::RigGeometry::GpuSkinning)
    MetalSkinningBuffer = 7,
};

struct ShadowUniforms
{
    // Eye space to each shadow map's texture coordinates and OpenGL window depth
    METAL_FLOAT4X4 shadowSpace[MetalMaxShadowMaps];
    // Eye space to each shadow map's valid region, for perspective shadow maps
    METAL_FLOAT4X4 validRegion[MetalMaxShadowMaps];
    // x: maximum shadow distance, y: fade start, z: normal offset distance, w: valid regions given
    METAL_FLOAT4 params;
};

enum MetalShaderMode
{
    MetalShaderModeSurface = 0,
    MetalShaderModeSky = 1,
    // A portal opening, showing the view rendered behind it
    MetalShaderModePortal = 2,
    // The shader water: waterVertex and waterFragment in water.metal
    MetalShaderModeWater = 3,
    // Depth-only shadow map casting; shadowCastFragment, when alpha matters
    MetalShaderModeShadowCast = 4,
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

// Texture coordinates of each MetalMapSlot: its texture matrix's 2D affine part as rows, applied to (u, v, 1) of a
// texture coordinate channel. row0.w holds that channel's index.
struct MapUniforms
{
    METAL_FLOAT4 transforms[MetalNumMapSlots * 2];
};

struct MaterialUniforms
{
    METAL_FLOAT4 envMapColor;
    // The bump map's 2x2 matrix, row by row
    METAL_FLOAT4 bumpMapMatrix;
    // xy: the environment map luma scale and bias
    METAL_FLOAT4 envMapLumaBias;
};

// Fragment texture indices of waterFragment
enum MetalWaterTexture
{
    MetalWaterTextureNormalMap = 0,
    // The reflection render target, in OpenGL row order
    MetalWaterTextureReflection = 1,
    // The ripple simulation's result
    MetalWaterTextureRipples = 2,
    // The scene before transparent geometry, as copied from the frame
    MetalWaterTextureOpaqueColor = 3,
    MetalWaterTextureOpaqueDepth = 4,
};

struct WaterUniforms
{
    METAL_FLOAT4X4 modelViewProjection;
    METAL_FLOAT4X4 modelView;
    // xyz: the water node's world position, w: simulation time in seconds
    METAL_FLOAT4 nodePosition;
    // xyz: the player's world position, w: rain intensity
    METAL_FLOAT4 playerPosition;
    // xyz: the camera position in the water's model space, w: near plane
    METAL_FLOAT4 cameraPosition;
    // xyz: the sun direction in the water's model space, w: far plane
    METAL_FLOAT4 sunDirection;
    // a: sun visibility
    METAL_FLOAT4 sunSpecular;
    METAL_FLOAT4 sunAmbient;
    METAL_FLOAT4 fogColor;
    // x: fog start, y: fog end
    METAL_FLOAT4 fogRange;
    // x: ripple map size in texels, y: world units per ripple texel, zw: opaque color texture size in pixels
    METAL_FLOAT4 rippleParams;
    // x: opaque copies available, y: sunlight scattering, z: wobbly shores, w: rain ripple detail (0 to 2)
    METAL_INT4 flags;
};

// Uniforms of the ripple simulation passes in ripples.metal
struct RippleUniforms
{
    // xy: offset in texels since the last step, z: simulation time, w: emitted ripple count
    METAL_FLOAT4 params;
    // xy: position in texels, z: wave size in texels
    METAL_FLOAT4 positions[100];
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
    // x: emissive multiplier, y: point size in pixels, z: alpha (including actor fade), w: specular strength
    METAL_FLOAT4 materialParams;
    // rgb: specular color, a: shininess
    METAL_FLOAT4 materialSpecular;
    METAL_FLOAT4 sunDirection;
    METAL_FLOAT4 sunDiffuse;
    METAL_FLOAT4 sunAmbient;
    METAL_FLOAT4 sunSpecular;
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
    METAL_FLOAT4 waterClipPlane;
    // x: SceneUtil::VertexColorModes, y: unused, z: diffuse texture, w: fog
    METAL_INT4 flags;
    // x: blend map, y: shadow casting with the diffuse map's alpha, z: terrain composite map pass, w: shadow casting
    // discards translucent fragments
    METAL_INT4 flags2;
};

#undef METAL_FLOAT4X4
#undef METAL_FLOAT4
#undef METAL_INT4

#endif
