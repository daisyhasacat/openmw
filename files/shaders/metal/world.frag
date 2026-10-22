#version 450

// DrawUniforms must match Metal::DrawUniforms in components/metal/scenerenderer.mm.

layout(std140, set = 0, binding = 0) uniform DrawUniforms
{
    mat4 modelViewProjection;
    mat4 modelView;
    mat4 diffuseTexMatrix;
    mat4 blendMapTexMatrix;
    vec4 materialDiffuse;
    vec4 materialAmbient;
    vec4 materialEmission;
    // x: emissive multiplier
    vec4 materialParams;
    vec4 sunDirection;
    vec4 sunDiffuse;
    vec4 sunAmbient;
    vec4 fogColor;
    // x: fog start, y: fog end
    vec4 fogRange;
    // x: reference value, y: comparison, as an offset from GL_NEVER
    vec4 alphaTest;
    // The sky shader's diffuseColor uniform
    vec4 skyColor;
    // x: sky pass, y: opacity
    vec4 skyParams;
    vec4 moonBlend;
    vec4 atmosphereFade;
    vec4 portalExitPlane;
    vec4 portalBodyPlane;
    // x: SceneUtil::VertexColorModes, y: lighting, z: diffuse texture, w: fog
    ivec4 flags;
    // x: blend map, y: sky, z: terrain composite map pass
    ivec4 flags2;
}
u;

layout(set = 0, binding = 1) uniform sampler2D diffuseMap;
// The terrain blend map, the global map's alpha map, or the moon's mask on the sky
layout(set = 0, binding = 2) uniform sampler2D blendMap;

layout(location = 0) in vec2 passTexCoord;
layout(location = 1) in vec4 passColor;
layout(location = 2) in vec3 passViewNormal;
layout(location = 3) in vec3 passViewPosition;
layout(location = 4) in vec2 passBlendMapTexCoord;
layout(location = 5) in vec4 passPortalPosition;

layout(location = 0) out vec4 outColor;

const int ColorMode_Emission = 1;
const int ColorMode_AmbientAndDiffuse = 2;
const int ColorMode_Ambient = 3;
const int ColorMode_Diffuse = 4;

const int PASS_ATMOSPHERE = 0;
const int PASS_ATMOSPHERE_NIGHT = 1;
const int PASS_CLOUDS = 2;
const int PASS_MOON = 3;
const int PASS_SUN = 4;
const int PASS_SUNGLARE = 6;

bool passesAlphaTest(float alpha)
{
    float reference = u.alphaTest.x;
    switch (int(u.alphaTest.y))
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
vec4 paintSky()
{
    int pass = int(u.skyParams.x);
    float opacity = u.skyParams.y;
    vec4 color = vec4(0.0);

    if (pass == PASS_ATMOSPHERE)
    {
        color = u.skyColor;
        color.a *= passColor.a;
    }
    else if (pass == PASS_ATMOSPHERE_NIGHT)
    {
        color = texture(diffuseMap, passTexCoord);
        color.a *= passColor.a * opacity;
    }
    else if (pass == PASS_CLOUDS)
    {
        color = texture(diffuseMap, passTexCoord);
        color.a *= passColor.a * opacity;
        color.rgb = clamp(color.rgb * u.skyColor.rgb, 0.0, 1.0);
        color = mix(vec4(u.fogColor.rgb, color.a), color, passColor.a);
    }
    else if (pass == PASS_MOON)
    {
        vec4 phase = texture(diffuseMap, passTexCoord);
        vec4 mask = texture(blendMap, passTexCoord);
        float maskAlpha = mask.a * u.atmosphereFade.a;
        color.rgb = mask.rgb * u.atmosphereFade.rgb * maskAlpha + phase.rgb * u.moonBlend.rgb * phase.a * u.atmosphereFade.a;
        color.a = maskAlpha;
    }
    else if (pass == PASS_SUN)
    {
        color = texture(diffuseMap, passTexCoord);
        color.a *= opacity;
    }
    else if (pass == PASS_SUNGLARE)
        color = u.skyColor;

    return color;
}

void main()
{
    if (dot(vec4(passViewPosition, 1.0), u.portalExitPlane) < 0.0
        || dot(vec4(passViewPosition, 1.0), u.portalBodyPlane) < 0.0)
        discard;
    if (u.flags2.w != 0)
    {
        vec2 uv = passPortalPosition.xy / passPortalPosition.w * 0.5 + 0.5;
        outColor = vec4(texture(diffuseMap, uv).rgb, 1.0);
        return;
    }
    if (u.flags2.y != 0)
    {
        outColor = paintSky();
        return;
    }

    int colorMode = u.flags.x;
    vec4 diffuse = (colorMode == ColorMode_AmbientAndDiffuse || colorMode == ColorMode_Diffuse) ? passColor : u.materialDiffuse;
    vec4 texel = u.flags.z != 0 ? texture(diffuseMap, passTexCoord) : vec4(1.0);
    // As in compatibility/terrain_composite.frag, layer textures are opaque and only the blend map adds coverage.
    if (u.flags2.z != 0)
        texel.a = 1.0;

    vec4 color = vec4(diffuse.rgb, diffuse.a * texel.a);

    if (u.flags.y != 0)
    {
        vec3 ambient = (colorMode == ColorMode_AmbientAndDiffuse || colorMode == ColorMode_Ambient) ? passColor.rgb : u.materialAmbient.rgb;
        vec3 emission = (colorMode == ColorMode_Emission ? passColor.rgb : u.materialEmission.rgb) * u.materialParams.x;
        float lambert = max(dot(normalize(passViewNormal), u.sunDirection.xyz), 0.0);
        color.rgb = clamp(u.sunAmbient.rgb * ambient + u.sunDiffuse.rgb * lambert * diffuse.rgb + emission, 0.0, 1.0);
    }
    color.rgb *= texel.rgb;

    if (u.flags2.x != 0)
        color.a *= texture(blendMap, passBlendMapTexCoord).a;

    if (!passesAlphaTest(color.a))
        discard;

    if (u.flags.w != 0)
    {
        float distance = length(passViewPosition);
        float fog = clamp((distance - u.fogRange.x) / max(u.fogRange.y - u.fogRange.x, 1.0), 0.0, 1.0);
        color.rgb = mix(color.rgb, u.fogColor.rgb, fog);
    }

    outColor = color;
}
