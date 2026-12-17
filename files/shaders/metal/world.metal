#include <metal_stdlib>

#include "shaderinterface.h"

using namespace metal;

// Objects, terrain and the sky, as files/shaders/compatibility/objects.frag, terrain.frag and sky.frag do: the sun with
// its shadow maps and the clustered point lights with specular highlights, fog, and the material maps. Shadow map
// casting is here too; the water is in water.metal.

// Each pipeline specializes these, so a variant carries only the work its draws need. Without alpha testing or
// portal clipping, a draw never discards, and the GPU keeps hidden surface removal and early depth testing for it.
constant bool sAlphaTest [[function_constant(MetalFunctionConstantAlphaTest)]];
constant bool sClipPlanes [[function_constant(MetalFunctionConstantClipPlanes)]];
constant int sShaderMode [[function_constant(MetalFunctionConstantShaderMode)]];
constant bool sLit [[function_constant(MetalFunctionConstantLit)]];
constant bool sPointLights [[function_constant(MetalFunctionConstantPointLights)]];
constant uint sMaps [[function_constant(MetalFunctionConstantMaps)]];
constant int sUVChannels [[function_constant(MetalFunctionConstantUVChannels)]];
constant int sShadowMaps [[function_constant(MetalFunctionConstantShadowMaps)]];
constant bool sShadows = sShadowMaps > 0;
constant bool sNormalsOutput [[function_constant(MetalFunctionConstantNormalsOutput)]];
constant bool sSkinned [[function_constant(MetalFunctionConstantSkinned)]];

constant bool sDark = (sMaps & MetalMapDark) != 0;
constant bool sDetail = (sMaps & MetalMapDetail) != 0;
constant bool sDecal = (sMaps & MetalMapDecal) != 0;
constant bool sEmissive = (sMaps & MetalMapEmissive) != 0;
constant bool sNormal = (sMaps & MetalMapNormal) != 0;
constant bool sBump = (sMaps & MetalMapBump) != 0;
constant bool sSpecular = (sMaps & MetalMapSpecular) != 0;
constant bool sGloss = (sMaps & MetalMapGloss) != 0;
constant bool sEnv = (sMaps & MetalMapEnv) != 0;
constant bool sNormalHeight = sNormal && (sMaps & MetalMapNormalHeight) != 0;
constant bool sReconstructNormalZ = (sMaps & MetalMapReconstructNormalZ) != 0;
constant bool sPreLightEnv = (sMaps & MetalMapPreLightEnv) != 0;
// With a normal map, the environment map coordinates come from the per-pixel normal instead.
constant bool sEnvFromVertex = sEnv && !sNormal;
constant bool sMapCoords = sDark || sDetail || sDecal || sEmissive || sNormal || sBump || sSpecular || sGloss;
constant bool sTexCoord2 = sUVChannels > 2;
constant bool sTexCoord3 = sUVChannels > 3;

struct WorldVertexIn
{
    float3 position [[attribute(0)]];
    float3 normal [[attribute(1)]];
    float4 color [[attribute(2)]];
    // Texture coordinate channels. Channel 1 is the second texture coordinate set, or the first one again when a mesh
    // has only one.
    float2 texCoord [[attribute(3)]];
    float2 texCoord1 [[attribute(4)]];
    float2 texCoord2 [[attribute(5), function_constant(sTexCoord2)]];
    float2 texCoord3 [[attribute(6), function_constant(sTexCoord3)]];
    // xyz: object-space tangent, w: bitangent sign, as osgUtil::TangentSpaceGenerator writes them
    float4 tangent [[attribute(7), function_constant(sNormal)]];
    // Skinning: palette indices and weights; see skin()
    ushort4 boneIndices [[attribute(8), function_constant(sSkinned)]];
    float4 boneWeights [[attribute(9), function_constant(sSkinned)]];
};

// Skins a vertex as SceneUtil::RigGeometry does on the CPU: the bones' weighted sum, then the transform at palette[0].
// A vertex without influences keeps its position.
static void skin(thread float3& position, thread float3* normal, thread float3* tangent, ushort4 indices,
    float4 weights, constant float4x4* palette)
{
    if (indices.x == 0xffff)
        return;
    float3 skinnedPosition = 0.0;
    float3 skinnedNormal = 0.0;
    float3 skinnedTangent = 0.0;
    for (int i = 0; i < 4; ++i)
    {
        const float weight = weights[i];
        if (weight == 0.0)
            continue;
        const float4x4 bone = palette[indices[i]];
        skinnedPosition += weight * (bone * float4(position, 1.0)).xyz;
        if (normal)
            skinnedNormal += weight * (bone * float4(*normal, 0.0)).xyz;
        if (tangent)
            skinnedTangent += weight * (bone * float4(*tangent, 0.0)).xyz;
    }
    const float4x4 transform = palette[0];
    position = (transform * float4(skinnedPosition, 1.0)).xyz;
    if (normal)
        *normal = (transform * float4(skinnedNormal, 0.0)).xyz;
    if (tangent)
        *tangent = (transform * float4(skinnedTangent, 0.0)).xyz;
}

static void skin(thread WorldVertexIn& in, constant float4x4* palette)
{
    float3 tangent = sNormal ? in.tangent.xyz : float3(0.0);
    skin(in.position, &in.normal, sNormal ? &tangent : nullptr, in.boneIndices, in.boneWeights, palette);
    if (sNormal)
        in.tangent.xyz = tangent;
}

// Shared by WorldVertexOut and WorldPointVertexOut
#define WORLD_VERTEX_OUT_MEMBERS                                                                                       \
    float4 position [[position]];                                                                                      \
    float2 texCoord;                                                                                                   \
    float4 color;                                                                                                      \
    float3 viewNormal;                                                                                                 \
    float3 viewPosition;                                                                                               \
    float2 blendMapTexCoord;                                                                                           \
    /* The clip position before any depth adjustment, for screen-space lookups */                                      \
    float4 clipPosition;                                                                                               \
    float2 darkUV [[function_constant(sDark)]];                                                                        \
    float2 detailUV [[function_constant(sDetail)]];                                                                    \
    float2 decalUV [[function_constant(sDecal)]];                                                                      \
    float2 emissiveUV [[function_constant(sEmissive)]];                                                                \
    float2 normalUV [[function_constant(sNormal)]];                                                                    \
    float2 bumpUV [[function_constant(sBump)]];                                                                        \
    float2 specularUV [[function_constant(sSpecular)]];                                                                \
    float2 glossUV [[function_constant(sGloss)]];                                                                      \
    float2 envUV [[function_constant(sEnvFromVertex)]];                                                                \
    /* xyz: view-space tangent, w: bitangent sign */                                                                   \
    float4 viewTangent [[function_constant(sNormal)]];

struct WorldVertexOut
{
    WORLD_VERTEX_OUT_MEMBERS
};

constant int ColorMode_Emission = 1;
constant int ColorMode_AmbientAndDiffuse = 2;
constant int ColorMode_Ambient = 3;
constant int ColorMode_Diffuse = 4;
constant int ColorMode_Specular = 5;

constant int PASS_ATMOSPHERE = 0;
constant int PASS_ATMOSPHERE_NIGHT = 1;
constant int PASS_CLOUDS = 2;
constant int PASS_MOON = 3;
constant int PASS_SUN = 4;
constant int PASS_SUNGLARE = 6;

// From lib/material/parallax.glsl
constant float PARALLAX_SCALE = 0.04;
constant float PARALLAX_BIAS = -0.02;

static float2 texCoordChannel(WorldVertexIn in, int channel)
{
    if (sTexCoord3 && channel == 3)
        return in.texCoord3;
    if (sTexCoord2 && channel == 2)
        return in.texCoord2;
    if (channel == 1)
        return in.texCoord1;
    return in.texCoord;
}

static float2 mapCoord(WorldVertexIn in, constant MapUniforms& maps, int slot)
{
    const float4 row0 = maps.transforms[slot * 2];
    const float4 row1 = maps.transforms[slot * 2 + 1];
    const float3 uv = float3(texCoordChannel(in, int(row0.w)), 1.0);
    return float2(dot(row0.xyz, uv), dot(row1.xyz, uv));
}

// Sphere map coordinates, as objects.vert generates them
static float2 sphereMapCoord(float3 viewDirection, float3 viewNormal)
{
    const float3 r = reflect(viewDirection, viewNormal);
    const float m = 2.0 * sqrt(r.x * r.x + r.y * r.y + (r.z + 1.0) * (r.z + 1.0));
    return float2(r.x / m + 0.5, r.y / m + 0.5);
}

static WorldVertexOut transformVertex(WorldVertexIn in, constant DrawUniforms& u)
{
    WorldVertexOut out;
    // The CPU projection already maps depth to Metal's reversed [w, 0] range.
    out.position = u.modelViewProjection * float4(in.position, 1.0);
    out.clipPosition = out.position;
    // Reversed depth: retain portal coverage inside the near plane until the camera crosses the opening, but stay
    // behind the first-person slice so the opening never hides the hands or a held weapon.
    if (sShaderMode == MetalShaderModePortal)
        out.position.z = min(out.position.z, out.position.w * (1.0 - 2.0 * METAL_FIRST_PERSON_DEPTH_SLICE));
    out.texCoord = (u.diffuseTexMatrix * float4(in.texCoord, 0.0, 1.0)).xy;
    out.blendMapTexCoord = (u.blendMapTexMatrix * float4(in.texCoord1, 0.0, 1.0)).xy;
    out.color = in.color;
    out.viewNormal = (u.modelView * float4(in.normal, 0.0)).xyz;
    out.viewPosition = (u.modelView * float4(in.position, 1.0)).xyz;
    if (sNormal)
        out.viewTangent = float4((u.modelView * float4(in.tangent.xyz, 0.0)).xyz, in.tangent.w);
    if (sEnvFromVertex)
        out.envUV = sphereMapCoord(normalize(out.viewPosition), normalize(out.viewNormal));
    return out;
}

#define SET_MAP_COORDS(out, in, maps)                                                                                  \
    if (sDark)                                                                                                         \
        out.darkUV = mapCoord(in, maps, MetalMapSlotDark);                                                             \
    if (sDetail)                                                                                                       \
        out.detailUV = mapCoord(in, maps, MetalMapSlotDetail);                                                         \
    if (sDecal)                                                                                                        \
        out.decalUV = mapCoord(in, maps, MetalMapSlotDecal);                                                           \
    if (sEmissive)                                                                                                     \
        out.emissiveUV = mapCoord(in, maps, MetalMapSlotEmissive);                                                     \
    if (sNormal)                                                                                                       \
        out.normalUV = mapCoord(in, maps, MetalMapSlotNormal);                                                         \
    if (sBump)                                                                                                         \
        out.bumpUV = mapCoord(in, maps, MetalMapSlotBump);                                                             \
    if (sSpecular)                                                                                                     \
        out.specularUV = mapCoord(in, maps, MetalMapSlotSpecular);                                                     \
    if (sGloss)                                                                                                        \
        out.glossUV = mapCoord(in, maps, MetalMapSlotGloss);

vertex WorldVertexOut worldVertex(WorldVertexIn in [[stage_in]], constant DrawUniforms& u [[buffer(0)]],
    constant MapUniforms& maps [[buffer(MetalMaterialBufferMaps), function_constant(sMapCoords)]],
    constant float4x4* palette [[buffer(MetalSkinningBuffer), function_constant(sSkinned)]])
{
    if (sSkinned)
        skin(in, palette);
    WorldVertexOut out = transformVertex(in, u);
    if (sMapCoords)
    {
        SET_MAP_COORDS(out, in, maps)
    }
    return out;
}

// For geometry with point primitives, which need a size. The fragment shader reads the members it shares with
// WorldVertexOut.
struct WorldPointVertexOut
{
    WORLD_VERTEX_OUT_MEMBERS
    float pointSize [[point_size]];
};

vertex WorldPointVertexOut worldPointVertex(WorldVertexIn in [[stage_in]], constant DrawUniforms& u [[buffer(0)]],
    constant MapUniforms& maps [[buffer(MetalMaterialBufferMaps), function_constant(sMapCoords)]],
    constant float4x4* palette [[buffer(MetalSkinningBuffer), function_constant(sSkinned)]])
{
    if (sSkinned)
        skin(in, palette);
    const WorldVertexOut vertexOut = transformVertex(in, u);
    WorldPointVertexOut out;
    out.position = vertexOut.position;
    out.texCoord = vertexOut.texCoord;
    out.color = vertexOut.color;
    out.viewNormal = vertexOut.viewNormal;
    out.viewPosition = vertexOut.viewPosition;
    out.blendMapTexCoord = vertexOut.blendMapTexCoord;
    out.clipPosition = vertexOut.clipPosition;
    if (sNormal)
        out.viewTangent = vertexOut.viewTangent;
    if (sEnvFromVertex)
        out.envUV = vertexOut.envUV;
    if (sMapCoords)
    {
        SET_MAP_COORDS(out, in, maps)
    }
    out.pointSize = u.materialParams.y;
    return out;
}

// Shadow depth passes do not need normals, lighting positions, or material-map coordinates. Keep alpha coverage
// inputs only for the variants which discard fragments; opaque casters fetch positions alone.
struct ShadowVertexIn
{
    float3 position [[attribute(0)]];
    float4 color [[attribute(2), function_constant(sAlphaTest)]];
    float2 texCoord [[attribute(3), function_constant(sAlphaTest)]];
    ushort4 boneIndices [[attribute(8), function_constant(sSkinned)]];
    float4 boneWeights [[attribute(9), function_constant(sSkinned)]];
};

#define SHADOW_VERTEX_OUT_MEMBERS \
    float4 position [[position]]; \
    float2 texCoord [[function_constant(sAlphaTest)]]; \
    float4 color [[function_constant(sAlphaTest)]];

struct ShadowVertexOut
{
    SHADOW_VERTEX_OUT_MEMBERS
};

struct ShadowPointVertexOut
{
    SHADOW_VERTEX_OUT_MEMBERS
    float pointSize [[point_size]];
};

vertex ShadowVertexOut shadowVertex(ShadowVertexIn in [[stage_in]], constant DrawUniforms& u [[buffer(0)]],
    constant float4x4* palette [[buffer(MetalSkinningBuffer), function_constant(sSkinned)]])
{
    if (sSkinned)
        skin(in.position, nullptr, nullptr, in.boneIndices, in.boneWeights, palette);
    ShadowVertexOut out;
    out.position = u.modelViewProjection * float4(in.position, 1.0);
    if (sAlphaTest)
    {
        out.texCoord = (u.diffuseTexMatrix * float4(in.texCoord, 0.0, 1.0)).xy;
        out.color = in.color;
    }
    return out;
}

vertex ShadowPointVertexOut shadowPointVertex(ShadowVertexIn in [[stage_in]], constant DrawUniforms& u [[buffer(0)]],
    constant float4x4* palette [[buffer(MetalSkinningBuffer), function_constant(sSkinned)]])
{
    if (sSkinned)
        skin(in.position, nullptr, nullptr, in.boneIndices, in.boneWeights, palette);
    ShadowPointVertexOut out;
    out.position = u.modelViewProjection * float4(in.position, 1.0);
    if (sAlphaTest)
    {
        out.texCoord = (u.diffuseTexMatrix * float4(in.texCoord, 0.0, 1.0)).xy;
        out.color = in.color;
    }
    out.pointSize = u.materialParams.y;
    return out;
}

static bool passesAlphaTest(float alpha, float4 alphaTest)
{
    const float reference = alphaTest.x;
    switch (int(alphaTest.y))
    {
        case 0:
            return false;
        case 1:
            return alpha < reference;
        case 2:
            return alpha == reference;
        case 3:
            return alpha <= reference;
        case 4:
            return alpha > reference;
        case 5:
            return alpha != reference;
        case 6:
            return alpha >= reference;
        default:
            return true;
    }
}

// Follows paint* in compatibility/sky.frag.
static float4 paintSky(WorldVertexOut in, constant DrawUniforms& u, texture2d<float> diffuseMap,
    sampler diffuseSampler, texture2d<float> blendMap, sampler blendSampler)
{
    const int pass = int(u.skyParams.x);
    const float opacity = u.skyParams.y;
    float4 color = float4(0.0);

    if (pass == PASS_ATMOSPHERE)
    {
        color = u.skyColor;
        color.a *= in.color.a;
    }
    else if (pass == PASS_ATMOSPHERE_NIGHT)
    {
        color = diffuseMap.sample(diffuseSampler, in.texCoord);
        color.a *= in.color.a * opacity;
    }
    else if (pass == PASS_CLOUDS)
    {
        color = diffuseMap.sample(diffuseSampler, in.texCoord);
        color.a *= in.color.a * opacity;
        color.rgb = clamp(color.rgb * u.skyColor.rgb, 0.0, 1.0);
        color = mix(float4(u.fogColor.rgb, color.a), color, in.color.a);
    }
    else if (pass == PASS_MOON)
    {
        const float4 phase = diffuseMap.sample(diffuseSampler, in.texCoord);
        const float4 mask = blendMap.sample(blendSampler, in.texCoord);
        const float maskAlpha = mask.a * u.atmosphereFade.a;
        color.rgb = mask.rgb * u.atmosphereFade.rgb * maskAlpha
            + phase.rgb * u.moonBlend.rgb * phase.a * u.atmosphereFade.a;
        color.a = maskAlpha;
    }
    else if (pass == PASS_SUN)
    {
        color = diffuseMap.sample(diffuseSampler, in.texCoord);
        color.a *= opacity;
    }
    else if (pass == PASS_SUNGLARE)
        color = u.skyColor;

    return color;
}

// From lib/light/util.glsl
static float fadeCurve(float x)
{
    x = clamp(x, 0.0, 1.0);
    x = 1.0 - x * x;
    return 1.0 - x * x;
}

static float specularIntensity(float3 viewNormal, float3 viewDirection, float shininess, float3 lightDirection)
{
    if (dot(viewNormal, lightDirection) <= 0.0)
        return 0.0;
    const float3 halfVector = normalize(lightDirection - viewDirection);
    return pow(max(dot(viewNormal, halfVector), 0.0), shininess);
}

// As unshadowedLightRatio in compatibility/shadows_fragment.glsl. The shadow maps store Metal's reversed depth, so the
// OpenGL window depth d of a shadow coordinate compares as 1 - d >= stored.
static float unshadowedLightRatio(float3 viewPosition, float3 viewNormal, constant ShadowUniforms& shadows,
    array<depth2d<float>, MetalMaxShadowMaps> shadowMaps)
{
    constexpr sampler shadowSampler(compare_func::greater_equal, filter::linear, address::clamp_to_edge);
    const float distance = -viewPosition.z;
    const float maximumDistance = shadows.params.x;
    const float fadeStart = shadows.params.y;
    const float fade = clamp((distance - fadeStart) / max(maximumDistance - fadeStart, 1e-4), 0.0, 1.0);
    if (fade >= 1.0)
        return 1.0;

    const float4 offsetPosition = float4(viewPosition + viewNormal * shadows.params.z, 1.0);
    float shadowing = 1.0;
    for (int i = 0; i < sShadowMaps; ++i)
    {
        const float4 coords = shadows.shadowSpace[i] * offsetPosition;
        const float3 xyz = coords.xyz / coords.w;
        if (any(xyz.xy <= 0.0) || any(xyz.xy >= 1.0))
            continue;
        shadowing = min(shadowMaps[i].sample_compare(shadowSampler, xyz.xy, 1.0 - xyz.z), shadowing);

        bool done = all(xyz < float3(0.95, 0.95, 1.0)) && all(xyz > float3(0.05, 0.05, 0.0));
        if (shadows.params.w != 0.0)
        {
            const float4 region = shadows.validRegion[i] * float4(viewPosition, 1.0);
            const float3 regionXYZ = region.xyz / region.w;
            done = done && all(regionXYZ < float3(1.0)) && all(regionXYZ.xy > float2(-1.0));
        }
        if (done)
            break;
    }
    return mix(shadowing, 1.0, fade);
}

struct Lighting
{
    float3 diffuse;
    float3 ambient;
    float3 specular;
};

// Adds the clustered point lights reaching this fragment, as calcPointLighting in lib/light/util.glsl does with
// clustered lighting enabled.
static void addPointLights(WorldVertexOut in, float3 viewNormal, float3 viewDirection, float shininess,
    constant ClusterUniforms& clusters, device const MetalPointLight* lights, device const uint2* grid,
    device const uint* indices, thread Lighting& lighting)
{
    const float near = clusters.depthParams.x;
    const float far = clusters.depthParams.y;
    const float depth = -in.viewPosition.z;
    if (depth < near || depth >= far)
        return;

    const int3 gridSize = clusters.gridSize.xyz;
    const float2 ndc = in.clipPosition.xy / in.clipPosition.w;
    const int2 tile = clamp(int2((ndc * 0.5 + 0.5) * float2(gridSize.xy)), int2(0), gridSize.xy - 1);
    const int slice = clamp(int(log(depth / near) * clusters.depthParams.z), 0, gridSize.z - 1);
    const uint2 cell = grid[tile.x + tile.y * gridSize.x + slice * gridSize.x * gridSize.y];

    for (uint i = 0; i < cell.y; ++i)
    {
        const MetalPointLight light = lights[indices[cell.x + i]];
        const float3 toLight = light.position.xyz - in.viewPosition;
        const float distance = length(toLight);
        if (distance > light.radius)
            continue;

        float attenuation = 1.0
            / (light.constantAttenuation + light.linearAttenuation * distance
                + light.quadraticAttenuation * distance * distance);
        // Fade illumination out to zero at the light's radius, and before the cluster far plane.
        attenuation *= 1.0 - fadeCurve((distance / light.radius - 0.75) / 0.25);
        attenuation *= 1.0 - fadeCurve((depth - (far - light.radius)) / light.radius);

        const float3 lightDirection = toLight / distance;
        lighting.diffuse += light.diffuse.rgb * max(dot(viewNormal, lightDirection), 0.0) * attenuation;
        lighting.ambient += light.ambient.rgb * attenuation;
        lighting.specular
            += light.specular.rgb * specularIntensity(viewNormal, viewDirection, shininess, lightDirection) * attenuation;
    }
}

struct WorldFragmentOut
{
    float4 color [[color(0)]];
    // View-space normals for post-processing, as objects.frag writes them to gl_FragData[1]
    float4 normal [[color(1), function_constant(sNormalsOutput)]];
};

static WorldFragmentOut fragmentOut(float4 color, float3 viewNormal)
{
    WorldFragmentOut out;
    out.color = color;
    if (sNormalsOutput)
        out.normal = float4(viewNormal * 0.5 + 0.5, 1.0);
    return out;
}

fragment WorldFragmentOut worldFragment(WorldVertexOut in [[stage_in]], constant DrawUniforms& u [[buffer(0)]],
    texture2d<float> diffuseMap [[texture(MetalTextureDiffuse)]],
    sampler diffuseSampler [[sampler(MetalTextureDiffuse)]],
    texture2d<float> blendMap [[texture(MetalTextureBlendMap)]],
    sampler blendSampler [[sampler(MetalTextureBlendMap)]],
    texture2d<float> darkMap [[texture(MetalTextureFirstMap + MetalMapSlotDark), function_constant(sDark)]],
    sampler darkSampler [[sampler(MetalTextureFirstMap + MetalMapSlotDark), function_constant(sDark)]],
    texture2d<float> detailMap [[texture(MetalTextureFirstMap + MetalMapSlotDetail), function_constant(sDetail)]],
    sampler detailSampler [[sampler(MetalTextureFirstMap + MetalMapSlotDetail), function_constant(sDetail)]],
    texture2d<float> decalMap [[texture(MetalTextureFirstMap + MetalMapSlotDecal), function_constant(sDecal)]],
    sampler decalSampler [[sampler(MetalTextureFirstMap + MetalMapSlotDecal), function_constant(sDecal)]],
    texture2d<float> emissiveMap
    [[texture(MetalTextureFirstMap + MetalMapSlotEmissive), function_constant(sEmissive)]],
    sampler emissiveSampler [[sampler(MetalTextureFirstMap + MetalMapSlotEmissive), function_constant(sEmissive)]],
    texture2d<float> normalMap [[texture(MetalTextureFirstMap + MetalMapSlotNormal), function_constant(sNormal)]],
    sampler normalSampler [[sampler(MetalTextureFirstMap + MetalMapSlotNormal), function_constant(sNormal)]],
    texture2d<float> bumpMap [[texture(MetalTextureFirstMap + MetalMapSlotBump), function_constant(sBump)]],
    sampler bumpSampler [[sampler(MetalTextureFirstMap + MetalMapSlotBump), function_constant(sBump)]],
    texture2d<float> specularMap
    [[texture(MetalTextureFirstMap + MetalMapSlotSpecular), function_constant(sSpecular)]],
    sampler specularSampler [[sampler(MetalTextureFirstMap + MetalMapSlotSpecular), function_constant(sSpecular)]],
    texture2d<float> glossMap [[texture(MetalTextureFirstMap + MetalMapSlotGloss), function_constant(sGloss)]],
    sampler glossSampler [[sampler(MetalTextureFirstMap + MetalMapSlotGloss), function_constant(sGloss)]],
    texture2d<float> envMap [[texture(MetalTextureEnv), function_constant(sEnv)]],
    sampler envSampler [[sampler(MetalTextureEnv), function_constant(sEnv)]],
    constant MaterialUniforms& material [[buffer(MetalMaterialBufferMaterial), function_constant(sEnv)]],
    constant ClusterUniforms& clusters [[buffer(MetalLightBufferClusterUniforms), function_constant(sPointLights)]],
    device const MetalPointLight* lights [[buffer(MetalLightBufferPointLights), function_constant(sPointLights)]],
    device const uint2* grid [[buffer(MetalLightBufferGrid), function_constant(sPointLights)]],
    device const uint* indices [[buffer(MetalLightBufferIndices), function_constant(sPointLights)]],
    constant ShadowUniforms& shadows [[buffer(MetalShadowBuffer), function_constant(sShadows)]],
    array<depth2d<float>, MetalMaxShadowMaps> shadowMaps
    [[texture(MetalTextureFirstShadowMap), function_constant(sShadows)]])
{
    if (sClipPlanes)
    {
        const float4 position = float4(in.viewPosition, 1.0);
        if (dot(position, u.portalExitPlane) < 0.0 || dot(position, u.portalBodyPlane) < 0.0
            || dot(position, u.waterClipPlane) < 0.0)
            discard_fragment();
    }
    if (sShaderMode == MetalShaderModePortal)
    {
        const float2 uv = in.clipPosition.xy / in.clipPosition.w * 0.5 + 0.5;
        return fragmentOut(float4(diffuseMap.sample(diffuseSampler, uv).rgb, 1.0), float3(0.0, 0.0, 1.0));
    }
    if (sShaderMode == MetalShaderModeSky)
        return fragmentOut(paintSky(in, u, diffuseMap, diffuseSampler, blendMap, blendSampler), float3(0.0, 0.0, 1.0));

    const int colorMode = u.flags.x;
    const float4 diffuseColor
        = (colorMode == ColorMode_AmbientAndDiffuse || colorMode == ColorMode_Diffuse) ? in.color : u.materialDiffuse;
    const float3 viewDirection = normalize(in.viewPosition);

    // Tangent space, for normal and parallax mapping
    float3x3 tangentToView = float3x3(1.0);
    if (sNormal)
    {
        const float3 normal = normalize(in.viewNormal);
        const float3 tangent = normalize(in.viewTangent.xyz);
        tangentToView = float3x3(tangent, cross(normal, tangent) * in.viewTangent.w, normal);
    }

    // Parallax offsets only the diffuse and normal maps; the other maps likely use different coordinates.
    float2 offset = float2(0.0);
    if (sNormalHeight)
    {
        const float height = normalMap.sample(normalSampler, in.normalUV).a;
        offset = (transpose(tangentToView) * -viewDirection).xy * (height * PARALLAX_SCALE + PARALLAX_BIAS);
    }

    float4 color = u.flags.z != 0 ? diffuseMap.sample(diffuseSampler, in.texCoord + offset) : float4(1.0);
    // As in compatibility/terrain_composite.frag, layer textures are opaque and only the blend map adds coverage.
    if (u.flags2.z != 0)
        color.a = 1.0;
    color.a *= diffuseColor.a * u.materialParams.z;

    if (sDark)
        color *= darkMap.sample(darkSampler, in.darkUV);

    if (u.flags2.x != 0)
        color.a *= blendMap.sample(blendSampler, in.blendMapTexCoord).a;

    if (sAlphaTest && !passesAlphaTest(color.a, u.alphaTest))
        discard_fragment();

    float3 viewNormal;
    if (sNormal)
    {
        float3 normal = normalMap.sample(normalSampler, in.normalUV + offset).xyz * 2.0 - 1.0;
        if (sReconstructNormalZ)
            normal.z = sqrt(saturate(1.0 - dot(normal.xy, normal.xy)));
        viewNormal = normalize(tangentToView * normal);
    }
    else
        viewNormal = normalize(in.viewNormal);

    if (sDetail)
        color.rgb *= detailMap.sample(detailSampler, in.detailUV).rgb * 2.0;

    if (sDecal)
    {
        const float4 decal = decalMap.sample(decalSampler, in.decalUV);
        color.rgb = mix(color.rgb, decal.rgb, decal.a * diffuseColor.a);
    }

    float3 envEffect = float3(0.0);
    if (sEnv)
    {
        float2 envCoord;
        if (sEnvFromVertex)
            envCoord = in.envUV;
        else
            envCoord = sphereMapCoord(viewDirection, viewNormal);
        float envLuma = 1.0;
        if (sBump)
        {
            const float4 bump = bumpMap.sample(bumpSampler, in.bumpUV);
            envCoord += float2(dot(bump.rg, material.bumpMapMatrix.xy), dot(bump.rg, material.bumpMapMatrix.zw));
            envLuma = clamp(bump.b * material.envMapLumaBias.x + material.envMapLumaBias.y, 0.0, 1.0);
        }
        envEffect = envMap.sample(envSampler, envCoord).rgb * material.envMapColor.rgb * envLuma;
        if (sGloss)
            envEffect *= glossMap.sample(glossSampler, in.glossUV).rgb;
        if (sPreLightEnv)
            color.rgb += envEffect;
    }

    if (sLit)
    {
        float shininess = u.materialSpecular.a;
        float3 specularColor = colorMode == ColorMode_Specular ? in.color.rgb : u.materialSpecular.rgb;
        if (sSpecular)
        {
            const float4 specularTexel = specularMap.sample(specularSampler, in.specularUV);
            shininess = specularTexel.a * 255.0;
            specularColor = specularTexel.rgb;
        }
        shininess = max(shininess, 1e-4);

        // Shadows dim the sun only; the offset follows the geometry's normal, as shadows_vertex.glsl does.
        float shadowing = 1.0;
        if (sShadows)
            shadowing = unshadowedLightRatio(in.viewPosition, normalize(in.viewNormal), shadows, shadowMaps);

        Lighting lighting;
        lighting.diffuse = u.sunDiffuse.rgb * max(dot(viewNormal, u.sunDirection.xyz), 0.0) * shadowing;
        lighting.ambient = u.sunAmbient.rgb;
        lighting.specular = u.sunSpecular.rgb
            * specularIntensity(viewNormal, viewDirection, shininess, u.sunDirection.xyz) * shadowing;
        if (sPointLights)
            addPointLights(in, viewNormal, viewDirection, shininess, clusters, lights, grid, indices, lighting);

        const float3 ambientColor = (colorMode == ColorMode_AmbientAndDiffuse || colorMode == ColorMode_Ambient)
            ? in.color.rgb
            : u.materialAmbient.rgb;
        const float3 emissionColor
            = (colorMode == ColorMode_Emission ? in.color.rgb : u.materialEmission.rgb) * u.materialParams.x;
        const float3 light
            = clamp(diffuseColor.rgb * lighting.diffuse + ambientColor * lighting.ambient + emissionColor, 0.0, 1.0);
        color.rgb = color.rgb * light + specularColor * lighting.specular * u.materialParams.w;
    }
    else
        color.rgb *= diffuseColor.rgb;

    if (sEnv && !sPreLightEnv)
        color.rgb += envEffect;

    if (sEmissive)
        color.rgb += emissiveMap.sample(emissiveSampler, in.emissiveUV).rgb;

    if (u.flags.w != 0)
    {
        const float distance = length(in.viewPosition);
        const float fog = clamp((distance - u.fogRange.x) / max(u.fogRange.y - u.fogRange.x, 1.0), 0.0, 1.0);
        color.rgb = mix(color.rgb, u.fogColor.rgb, fog);
    }

    return fragmentOut(color, viewNormal);
}

// Shadow map casting where alpha decides coverage, as compatibility/shadowcasting.frag. Opaque casters draw without a
// fragment function.
fragment void shadowCastFragment(ShadowVertexOut in [[stage_in]], constant DrawUniforms& u [[buffer(0)]],
    texture2d<float> diffuseMap [[texture(MetalTextureDiffuse)]],
    sampler diffuseSampler [[sampler(MetalTextureDiffuse)]])
{
    // Vertex colors carry the alpha only in this color mode; otherwise the material's diffuse alpha does.
    float alpha = (u.flags.x == ColorMode_AmbientAndDiffuse ? in.color.a : u.materialDiffuse.a) * u.materialParams.z;
    if (u.flags2.y != 0)
        alpha *= diffuseMap.sample(diffuseSampler, in.texCoord).a;
    if (sAlphaTest && !passesAlphaTest(alpha, u.alphaTest))
        discard_fragment();
    // Translucent things, including invisible actors, cast no shadow.
    if (u.flags2.w != 0 && alpha <= 0.5)
        discard_fragment();
}
