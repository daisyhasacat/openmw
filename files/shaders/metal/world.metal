#include <metal_stdlib>

#include "shaderinterface.h"

using namespace metal;

// The sun, clustered point lights, fog, a diffuse texture and the sky passes. Specular lighting, normal maps and the
// water shader are not ported yet.

// Each pipeline specializes these, so a variant carries only the work its draws need. Without alpha testing or
// portal clipping, a draw never discards, and the GPU keeps hidden surface removal and early depth testing for it.
constant bool sAlphaTest [[function_constant(MetalFunctionConstantAlphaTest)]];
constant bool sClipPlanes [[function_constant(MetalFunctionConstantClipPlanes)]];
constant int sShaderMode [[function_constant(MetalFunctionConstantShaderMode)]];
constant bool sLit [[function_constant(MetalFunctionConstantLit)]];
constant bool sPointLights [[function_constant(MetalFunctionConstantPointLights)]];

struct WorldVertexIn
{
    float3 position [[attribute(0)]];
    float3 normal [[attribute(1)]];
    float4 color [[attribute(2)]];
    float2 texCoord [[attribute(3)]];
    // The second texture coordinate set, or the first one again when a mesh has only one
    float2 texCoord1 [[attribute(4)]];
};

struct WorldVertexOut
{
    float4 position [[position]];
    float2 texCoord;
    float4 color;
    float3 viewNormal;
    float3 viewPosition;
    float2 blendMapTexCoord;
    // The clip position before any depth adjustment, for screen-space lookups
    float4 clipPosition;
};

constant int ColorMode_Emission = 1;
constant int ColorMode_AmbientAndDiffuse = 2;
constant int ColorMode_Ambient = 3;
constant int ColorMode_Diffuse = 4;

constant int PASS_ATMOSPHERE = 0;
constant int PASS_ATMOSPHERE_NIGHT = 1;
constant int PASS_CLOUDS = 2;
constant int PASS_MOON = 3;
constant int PASS_SUN = 4;
constant int PASS_SUNGLARE = 6;

static WorldVertexOut transformVertex(WorldVertexIn in, constant DrawUniforms& u)
{
    WorldVertexOut out;
    // The CPU projection already maps depth to Metal's reversed [w, 0] range.
    out.position = u.modelViewProjection * float4(in.position, 1.0);
    out.clipPosition = out.position;
    // Reversed depth: retain portal coverage inside the near plane until the camera crosses the opening.
    if (sShaderMode == MetalShaderModePortal)
        out.position.z = min(out.position.z, out.position.w);
    out.texCoord = (u.diffuseTexMatrix * float4(in.texCoord, 0.0, 1.0)).xy;
    out.blendMapTexCoord = (u.blendMapTexMatrix * float4(in.texCoord1, 0.0, 1.0)).xy;
    out.color = in.color;
    out.viewNormal = (u.modelView * float4(in.normal, 0.0)).xyz;
    out.viewPosition = (u.modelView * float4(in.position, 1.0)).xyz;
    return out;
}

vertex WorldVertexOut worldVertex(WorldVertexIn in [[stage_in]], constant DrawUniforms& u [[buffer(0)]])
{
    return transformVertex(in, u);
}

// For geometry with point primitives, which need a size. The fragment shader reads the members it shares with
// WorldVertexOut.
struct WorldPointVertexOut
{
    float4 position [[position]];
    float2 texCoord;
    float4 color;
    float3 viewNormal;
    float3 viewPosition;
    float2 blendMapTexCoord;
    float4 clipPosition;
    float pointSize [[point_size]];
};

vertex WorldPointVertexOut worldPointVertex(WorldVertexIn in [[stage_in]], constant DrawUniforms& u [[buffer(0)]])
{
    const WorldVertexOut vertexOut = transformVertex(in, u);
    WorldPointVertexOut out;
    out.position = vertexOut.position;
    out.texCoord = vertexOut.texCoord;
    out.color = vertexOut.color;
    out.viewNormal = vertexOut.viewNormal;
    out.viewPosition = vertexOut.viewPosition;
    out.blendMapTexCoord = vertexOut.blendMapTexCoord;
    out.clipPosition = vertexOut.clipPosition;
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

// Adds the clustered point lights reaching this fragment, as calcPointLighting in lib/light/util.glsl does with
// clustered lighting enabled.
static void addPointLights(WorldVertexOut in, float3 viewNormal, constant ClusterUniforms& clusters,
    device const MetalPointLight* lights, device const uint2* grid, device const uint* indices,
    thread float3& diffuseLight, thread float3& ambientLight)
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

        const float lambert = max(dot(viewNormal, toLight / distance), 0.0);
        diffuseLight += light.diffuse.rgb * lambert * attenuation;
        ambientLight += light.ambient.rgb * attenuation;
    }
}

fragment float4 worldFragment(WorldVertexOut in [[stage_in]], constant DrawUniforms& u [[buffer(0)]],
    texture2d<float> diffuseMap [[texture(0)]], sampler diffuseSampler [[sampler(0)]],
    // The terrain blend map, the global map's alpha map, or the moon's mask on the sky
    texture2d<float> blendMap [[texture(1)]], sampler blendSampler [[sampler(1)]],
    constant ClusterUniforms& clusters [[buffer(MetalLightBufferClusterUniforms), function_constant(sPointLights)]],
    device const MetalPointLight* lights [[buffer(MetalLightBufferPointLights), function_constant(sPointLights)]],
    device const uint2* grid [[buffer(MetalLightBufferGrid), function_constant(sPointLights)]],
    device const uint* indices [[buffer(MetalLightBufferIndices), function_constant(sPointLights)]])
{
    if (sClipPlanes)
    {
        const float4 position = float4(in.viewPosition, 1.0);
        if (dot(position, u.portalExitPlane) < 0.0 || dot(position, u.portalBodyPlane) < 0.0)
            discard_fragment();
    }
    if (sShaderMode == MetalShaderModePortal)
    {
        const float2 uv = in.clipPosition.xy / in.clipPosition.w * 0.5 + 0.5;
        return float4(diffuseMap.sample(diffuseSampler, uv).rgb, 1.0);
    }
    if (sShaderMode == MetalShaderModeSky)
        return paintSky(in, u, diffuseMap, diffuseSampler, blendMap, blendSampler);

    const int colorMode = u.flags.x;
    const float4 diffuse
        = (colorMode == ColorMode_AmbientAndDiffuse || colorMode == ColorMode_Diffuse) ? in.color : u.materialDiffuse;
    float4 texel = u.flags.z != 0 ? diffuseMap.sample(diffuseSampler, in.texCoord) : float4(1.0);
    // As in compatibility/terrain_composite.frag, layer textures are opaque and only the blend map adds coverage.
    if (u.flags2.z != 0)
        texel.a = 1.0;

    float4 color = float4(diffuse.rgb, diffuse.a * texel.a);

    if (sLit)
    {
        const float3 ambient = (colorMode == ColorMode_AmbientAndDiffuse || colorMode == ColorMode_Ambient)
            ? in.color.rgb
            : u.materialAmbient.rgb;
        const float3 emission
            = (colorMode == ColorMode_Emission ? in.color.rgb : u.materialEmission.rgb) * u.materialParams.x;
        const float3 viewNormal = normalize(in.viewNormal);
        float3 diffuseLight = u.sunDiffuse.rgb * max(dot(viewNormal, u.sunDirection.xyz), 0.0);
        float3 ambientLight = u.sunAmbient.rgb;
        if (sPointLights)
            addPointLights(in, viewNormal, clusters, lights, grid, indices, diffuseLight, ambientLight);
        color.rgb = clamp(ambientLight * ambient + diffuseLight * diffuse.rgb + emission, 0.0, 1.0);
    }
    color.rgb *= texel.rgb;

    if (u.flags2.x != 0)
        color.a *= blendMap.sample(blendSampler, in.blendMapTexCoord).a;

    if (sAlphaTest && !passesAlphaTest(color.a, u.alphaTest))
        discard_fragment();

    if (u.flags.w != 0)
    {
        const float distance = length(in.viewPosition);
        const float fog = clamp((distance - u.fogRange.x) / max(u.fogRange.y - u.fogRange.x, 1.0), 0.0, 1.0);
        color.rgb = mix(color.rgb, u.fogColor.rgb, fog);
    }

    return color;
}
