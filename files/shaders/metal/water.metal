#include <metal_stdlib>

#include "shaderinterface.h"

using namespace metal;

// The shader water, following files/shaders/compatibility/water.frag. Screen coordinates follow OpenGL, with y up;
// samplers convert them for textures in Metal's row order. Shadows are not ported yet.

// Tweakables
constant float2 BIG_WAVES = float2(0.1, 0.1); // strength of big waves
constant float2 MID_WAVES = float2(0.1, 0.1); // strength of middle sized waves
constant float2 MID_WAVES_RAIN = float2(0.2, 0.2);
constant float2 SMALL_WAVES = float2(0.1, 0.1); // strength of small waves
constant float2 SMALL_WAVES_RAIN = float2(0.3, 0.3);

constant float WAVE_CHOPPYNESS = 0.05; // wave choppyness
constant float WAVE_SCALE = 75.0; // overall wave scale

constant float BUMP = 0.5; // overall water surface bumpiness
constant float BUMP_RAIN = 2.5;
constant float REFL_BUMP = 0.10; // reflection distortion amount

constant float SCATTER_AMOUNT = 0.3; // amount of sunlight scattering
constant float3 SCATTER_COLOUR = float3(0.0, 1.0, 0.95); // colour of sunlight scattering
constant float3 SUN_EXT = float3(0.45, 0.55, 0.68); // sunlight extinction

constant float SUN_SPEC_FADING_THRESHOLD = 0.15; // visibility at which sun specularity starts to fade
constant float SPEC_HARDNESS = 256.0; // specular highlights hardness
constant float SPEC_BUMPINESS = 5.0; // surface bumpiness boost for specular
constant float SPEC_BRIGHTNESS = 1.5; // boosts the brightness of the specular highlights

constant float VISIBILITY = 2500.0;
// At what water depth the bump map is suppressed for reflections and refractions, preventing artifacts at shores
constant float BUMP_SUPPRESS_DEPTH = 300.0;

constant float2 WIND_DIR = float2(0.5, -0.8);
constant float WIND_SPEED = 0.2;

// Fade out wobbly shores to mask precision errors; the effect is almost impossible to see at a distance.
constant float WOBBLY_SHORE_FADE_DISTANCE = 6200.0;

// From compatibility/fog.glsl
constant float3 WATER_COLOR = float3(0.090195, 0.115685, 0.12745);

struct WaterVertexIn
{
    float3 position [[attribute(0)]];
};

struct WaterVertexOut
{
    float4 position [[position]];
    float3 modelPosition;
    float3 worldPosition;
    float3 viewPosition;
    float2 rippleMapUV;
    // The clip position, for screen coordinates
    float4 clipPosition;
};

vertex WaterVertexOut waterVertex(WaterVertexIn in [[stage_in]], constant WaterUniforms& u [[buffer(0)]])
{
    WaterVertexOut out;
    out.position = u.modelViewProjection * float4(in.position, 1.0);
    out.clipPosition = out.position;
    out.modelPosition = in.position;
    out.worldPosition = in.position + u.nodePosition.xyz;
    const float rippleMapSize = u.rippleParams.x;
    const float rippleWorldScale = u.rippleParams.y;
    out.rippleMapUV = (out.worldPosition.xy - u.playerPosition.xy + rippleMapSize * rippleWorldScale / 2.0)
        / rippleMapSize / rippleWorldScale;
    out.viewPosition = (u.modelView * float4(in.position, 1.0)).xyz;
    return out;
}

static float2 normalCoords(float2 uv, float scale, float speed, float time, float timer1, float timer2,
    float3 previousNormal)
{
    return uv * (WAVE_SCALE * scale) + WIND_DIR * time * (WIND_SPEED * speed)
        - (previousNormal.xy / previousNormal.zz) * WAVE_CHOPPYNESS + float2(time * timer1, time * timer2);
}

// From lib/water/fresnel.glsl
static float fresnelDielectric(float3 incoming, float3 normal, float eta)
{
    const float c = abs(dot(incoming, normal));
    float g = eta * eta - 1.0 + c * c;
    if (g <= 0.0)
        return 1.0; // total internal reflection
    g = sqrt(g);
    const float a = (g - c) / (g + c);
    const float b = (c * (g + c) - 1.0) / (c * (g - c) + 1.0);
    return 0.5 * a * a * (1.0 + b * b);
}

// From lib/water/rain_ripples.glsl
constant float RAIN_RIPPLE_GAPS = 10.0;
constant float RAIN_RIPPLE_RADIUS = 0.2;
constant float RAIN_RING_TIME_OFFSET = 1.0 / 6.0;

static float scramble(float x, float z)
{
    return fract(pow(fract(x) * 3.0 + 1.0, z));
}

static float2 randOffset(float2 c, float time)
{
    time = fract(time / 1000.0);
    c = float2(c.x * c.y / 8.0 + c.y * 0.3 + c.x * 0.2, c.x * c.y / 14.0 + c.y * 0.5 + c.x * 0.7);
    c.x *= scramble(scramble(time + c.x / 1000.0, 4.0), 3.0) + 1.0;
    c.y *= scramble(scramble(time + c.y / 1000.0, 3.5), 3.0) + 1.0;
    return fract(c);
}

static float randPhase(float2 c)
{
    return fract((c.x * c.y) / (c.x + c.y + 0.1));
}

static float blip(float x)
{
    x = max(0.0, 1.0 - x * x);
    return x * x * x;
}

static float blipDerivative(float x)
{
    x = clamp(x, -1.0, 1.0);
    const float n = x * x - 1.0;
    return -6.0 * x * n * n;
}

static float4 circle(float2 coords, float2 corner, float adjustedTime, int detail)
{
    const float2 center
        = float2(0.5, 0.5) + (0.5 - RAIN_RIPPLE_RADIUS) * (2.0 * randOffset(corner, floor(adjustedTime)) - 1.0);
    const float phase = fract(adjustedTime);
    float2 toCenter = coords - center;

    const float r = RAIN_RIPPLE_RADIUS;
    const float d = length(toCenter);
    // -1 to 1 covers the breadth of the ripple's ring
    const float ringFollower = (phase - d / r) / RAIN_RING_TIME_OFFSET - 1.0;

    if (detail == 0)
    {
        // Ring-only ripples
        if (ringFollower < -1.0 || ringFollower > 0.5)
            return float4(0.0);
        const float energy = 1.0 - phase;
        return float4(0.0, 0.0, 0.0, blip(ringFollower * 2.0 + 0.5) * energy * energy);
    }

    // Normal mapped ripples
    if (ringFollower < -1.0 || ringFollower > 1.0)
        return float4(0.0);
    if (d > 1.0)
        toCenter /= d;

    const float height = blip(ringFollower * 2.0 + 0.5); // brightens the outer edge of the ring, for fake specularity
    const float rangeLimit = blip(min(0.0, ringFollower));
    const float energy = 1.0 - phase;

    const float2 normal2d = -toCenter * blipDerivative(ringFollower) * 5.0;
    float4 result = float4(normal2d, 0.5, height);
    result.xyw *= energy * energy;
    // Adjust the energy here so that w can serve as fake specularity.
    result.xyz = normalize(result.xyz) * energy * rangeLimit;
    result.z *= rangeLimit;
    return result;
}

static float4 rain(float2 uv, float time, int detail)
{
    uv *= RAIN_RIPPLE_GAPS;
    const float2 fractional = fract(uv);
    const float2 integral = floor(uv);
    const float adjustedTime = time * 1.2 + randPhase(integral);
    if (detail == 0)
        return circle(fractional, integral, adjustedTime, detail) * 1.5;

    const float4 a = circle(fractional, integral, adjustedTime, detail);
    const float4 b = circle(fractional, integral, adjustedTime - RAIN_RING_TIME_OFFSET, detail);
    const float4 c = circle(fractional, integral, adjustedTime - RAIN_RING_TIME_OFFSET * 2.0, detail);
    const float4 d = circle(fractional, integral, adjustedTime - RAIN_RING_TIME_OFFSET * 3.0, detail);
    float4 result;
    result.xy = a.xy - b.xy / 2.0 + c.xy / 4.0 - d.xy / 8.0;
    // z always points up
    result.z = a.z + b.z / 2.0 + c.z / 4.0 + d.z / 8.0;
    // Fake specularity looks odd with every ring, or with too bright inner rings.
    result.w = (a.w + c.w / 8.0) * 1.5;
    return result;
}

static float2 complexMultiply(float2 a, float2 b)
{
    return float2(a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x);
}

// Ripple normal in xyz and fake specularity in w
static float4 rainCombined(float2 uv, float time, int detail)
{
    float4 result = rain(uv, time, detail) + rain(complexMultiply(uv, float2(0.4, 0.7)) + float2(1.2, 3.0), time, detail);
    if (detail == 2)
        result += rain(uv * 0.75 + float2(3.7, 18.9), time, detail) + rain(uv * 0.9 + float2(5.7, 30.1), time, detail)
            + rain(uv * 1.0 + float2(10.5, 5.7), time, detail);
    return result;
}

// From lib/view/depth.glsl, for depth in Metal's reversed [1, 0] range
static float linearizeDepth(float depth, float near, float far)
{
    const float ndc = 2.0 * (1.0 - depth) - 1.0;
    return 2.0 * near * far / (far + near - ndc * (far - near));
}

struct OpaqueScene
{
    texture2d<float> color;
    depth2d<float> depth;
    sampler linear;
    sampler nearest;

    // OpenGL screen coordinates to Metal texture coordinates
    float2 uv(float2 screen) const { return float2(screen.x, 1.0 - screen.y); }

    float sampleDepth(float2 screen) const { return depth.sample(nearest, uv(screen)); }
    float3 sampleColor(float2 screen) const { return color.sample(linear, uv(screen)).rgb; }
};

static bool hasOpaqueGeometry(OpaqueScene scene, float2 coords, float2 screenSize)
{
    // Reversed depth clears to 0.
    const float2 texel = 1.0 / screenSize;
    float backgroundDepth = 1.0;
    for (int y = -1; y <= 1; ++y)
        for (int x = -1; x <= 1; ++x)
            backgroundDepth = min(backgroundDepth, abs(scene.sampleDepth(coords + float2(x, y) * texel)));
    return backgroundDepth > 0.0;
}

fragment float4 waterFragment(WaterVertexOut in [[stage_in]], constant WaterUniforms& u [[buffer(0)]],
    texture2d<float> normalMap [[texture(MetalWaterTextureNormalMap)]],
    sampler normalSampler [[sampler(MetalWaterTextureNormalMap)]],
    texture2d<float> reflectionMap [[texture(MetalWaterTextureReflection)]],
    texture2d<float> rippleMap [[texture(MetalWaterTextureRipples)]],
    texture2d<float> opaqueColor [[texture(MetalWaterTextureOpaqueColor)]],
    depth2d<float> opaqueDepth [[texture(MetalWaterTextureOpaqueDepth)]])
{
    constexpr sampler linearClamp(filter::linear, address::clamp_to_edge);
    constexpr sampler nearestClamp(filter::nearest, address::clamp_to_edge);
    constexpr sampler rippleSampler(filter::linear, address::clamp_to_border, border_color::transparent_black);
    const OpaqueScene scene{ opaqueColor, opaqueDepth, linearClamp, nearestClamp };
    const bool hasOpaque = u.flags.x != 0;
    const int rainRippleDetail = u.flags.w;

    const float near = u.cameraPosition.w;
    const float far = u.sunDirection.w;
    const float time = u.nodePosition.w;
    const float rainIntensity = u.playerPosition.w;
    const float linearDepth = -in.viewPosition.z;

    const float2 UV = in.worldPosition.xy / (8192.0 * 5.0) * 3.0;
    const float2 screenCoords = in.clipPosition.xy / in.clipPosition.w * 0.5 + 0.5;

    const float3 normal0 = 2.0
            * normalMap.sample(normalSampler, normalCoords(UV, 0.05, 0.04, time, -0.015, -0.005, float3(0.0, 0.0, 1.0)))
                  .rgb
        - 1.0;
    const float3 normal1
        = 2.0 * normalMap.sample(normalSampler, normalCoords(UV, 0.1, 0.08, time, 0.02, 0.015, normal0)).rgb - 1.0;
    const float3 normal2
        = 2.0 * normalMap.sample(normalSampler, normalCoords(UV, 0.25, 0.07, time, -0.04, -0.03, normal1)).rgb - 1.0;
    const float3 normal3
        = 2.0 * normalMap.sample(normalSampler, normalCoords(UV, 0.5, 0.09, time, 0.03, 0.04, normal2)).rgb - 1.0;
    const float3 normal4
        = 2.0 * normalMap.sample(normalSampler, normalCoords(UV, 1.0, 0.4, time, -0.02, 0.1, normal3)).rgb - 1.0;
    const float3 normal5
        = 2.0 * normalMap.sample(normalSampler, normalCoords(UV, 2.0, 0.7, time, 0.1, -0.06, normal4)).rgb - 1.0;

    float4 rainRipple = float4(0.0);
    if (rainIntensity > 0.01)
        rainRipple = rainCombined(in.modelPosition.xy / 1000.0, time, rainRippleDetail) * clamp(rainIntensity, 0.0, 1.0);

    float3 rippleAdd = rainRipple.xyz * 10.0;

    const float distanceToCenter = length(in.rippleMapUV - float2(0.5));
    const float blendClose = smoothstep(0.001, 0.02, distanceToCenter);
    const float blendFar = 1.0 - smoothstep(0.3, 0.4, distanceToCenter);
    const float distortionLevel = 2.0;
    rippleAdd += distortionLevel * float3(rippleMap.sample(rippleSampler, in.rippleMapUV).ba * blendFar * blendClose, 0.0);

    const float2 bigWaves = BIG_WAVES;
    const float2 midWaves = mix(MID_WAVES, MID_WAVES_RAIN, rainIntensity);
    const float2 smallWaves = mix(SMALL_WAVES, SMALL_WAVES_RAIN, rainIntensity);
    const float bump = mix(BUMP, BUMP_RAIN, rainIntensity);

    float3 normal = normal0 * bigWaves.x + normal1 * bigWaves.y + normal2 * midWaves.x + normal3 * midWaves.y
        + normal4 * smallWaves.x + normal5 * smallWaves.y + rippleAdd;
    normal = normalize(float3(-normal.x * bump, -normal.y * bump, normal.z));

    const float3 sunWorldDirection = u.sunDirection.xyz;
    const float3 cameraPosition = u.cameraPosition.xyz;
    const float3 viewDirection = normalize(in.modelPosition - cameraPosition);
    const float sunFade = length(u.sunAmbient.xyz);

    // Linear fog, as compatibility/fog.glsl computes it for the water surface
    const float fogValue = clamp((linearDepth - u.fogRange.x) / max(u.fogRange.y - u.fogRange.x, 1.0), 0.0, 1.0);
    const float fogScale = 1.0 - fogValue;
    const float3 fogOffset = u.fogColor.rgb * fogValue;

    // Fresnel: air to water, or water to air
    const float ior = cameraPosition.z >= 0.0 ? (1.333 / 1.0) : (1.0 / 1.333);
    const float fresnel = clamp(fresnelDielectric(viewDirection, normal, ior), 0.0, 1.0);

    const float2 reflectionCoordsOffset = normal.xy * REFL_BUMP;
    float2 refractionCoordsOffset = float2(0.0);
    const float surfaceDepth = linearizeDepth(in.position.z, near, far);
    float realWaterDepth = VISIBILITY * 2.0;
    if (hasOpaque)
    {
        // Undistorted water depth in the view direction, independent of the frustum
        realWaterDepth = linearizeDepth(scene.sampleDepth(screenCoords), near, far) - surfaceDepth;
        refractionCoordsOffset = reflectionCoordsOffset;
        const float depthSampleDistorted
            = linearizeDepth(scene.sampleDepth(screenCoords - refractionCoordsOffset), near, far);
        // Don't sample refraction from above water.
        if (depthSampleDistorted <= surfaceDepth)
            refractionCoordsOffset = float2(0.0);
        refractionCoordsOffset *= clamp(realWaterDepth / BUMP_SUPPRESS_DEPTH, 0.0, 1.0);
    }

    // The reflection target keeps OpenGL's row order, so OpenGL screen coordinates address it directly.
    const float3 reflection
        = reflectionMap.sample(linearClamp, screenCoords + reflectionCoordsOffset).rgb * fogScale + fogOffset;

    const float3 waterColor = WATER_COLOR * sunFade;

    float4 sunSpecular = u.sunSpecular;
    // Alpha is the sun's visibility; fade the lighting effects when it is low.
    sunSpecular.a = min(1.0, sunSpecular.a / SUN_SPEC_FADING_THRESHOLD);

    // Specular, with a constant from the original Blender shader
    const float SPEC_MAGIC = 1.55;
    const float3 specularNormal = normalize(float3(normal.x * SPEC_BUMPINESS, normal.y * SPEC_BUMPINESS, normal.z));
    const float3 viewReflectDirection = reflect(viewDirection, specularNormal);
    const float phongTerm = max(dot(viewReflectDirection, sunWorldDirection), 0.0);
    float specular = pow(atan(phongTerm * SPEC_MAGIC), SPEC_HARDNESS) * SPEC_BRIGHTNESS;
    specular = clamp(specular, 0.0, 1.0) * sunSpecular.a;

    // Artificial specularity makes rain ripples more noticeable.
    const float3 skyColorEstimate = float3(max(0.0, mix(-0.3, 1.0, sunFade)));
    float3 rainSpecular = abs(rainRipple.w) * mix(skyColorEstimate, float3(1.0), 0.05) * 0.5;
    const float waterTransparency = clamp(fresnel * 6.0 + specular, 0.0, 1.0);

    const float2 refractionCoords = screenCoords - refractionCoordsOffset;
    float3 refraction = hasOpaque ? scene.sampleColor(refractionCoords) : waterColor;
    const float3 rawRefraction = refraction;

    // Brighten the refraction underwater.
    if (cameraPosition.z < 0.0)
        refraction = clamp(refraction * 1.5, 0.0, 1.0);

    if (cameraPosition.z >= 0.0)
    {
        const float3 deepWaterColor = waterColor * fogScale + fogOffset;
        if (!hasOpaque || !hasOpaqueGeometry(scene, refractionCoords, u.rippleParams.zw))
            refraction = deepWaterColor;
        else
            refraction = mix(refraction, deepWaterColor, clamp(realWaterDepth / VISIBILITY - 1.0, 0.0, 1.0));
    }

    if (u.flags.y != 0)
    {
        float3 scatterNormal = normal0 * bigWaves.x * 0.5 + normal1 * bigWaves.y * 0.5 + normal2 * midWaves.x * 0.2
            + normal3 * midWaves.y * 0.2 + normal4 * smallWaves.x * 0.1 + normal5 * smallWaves.y * 0.1 + rippleAdd;
        scatterNormal = normalize(float3(-scatterNormal.xy * bump, scatterNormal.z));
        const float sunHeight = sunWorldDirection.z;
        const float3 scatterColour = mix(SCATTER_COLOUR * float3(1.0, 0.4, 0.0), SCATTER_COLOUR,
            max(1.0 - exp(-sunHeight * SUN_EXT), 0.0));
        const float scatterLambert = max(dot(sunWorldDirection, scatterNormal) * 0.7 + 0.3, 0.0);
        const float scatterReflectAngle = max(dot(reflect(sunWorldDirection, scatterNormal), viewDirection) * 2.0 - 1.2, 0.0);
        const float lightScatter = scatterLambert * scatterReflectAngle * SCATTER_AMOUNT * sunFade * sunSpecular.a
            * max(1.0 - exp(-sunHeight), 0.0);
        refraction = mix(refraction, scatterColour * fogScale + fogOffset, lightScatter);
    }

    float4 color = float4(mix(refraction, reflection, fresnel), 1.0);
    // There is no alpha here, so subdue the raindrop ripple specularity.
    rainSpecular *= waterTransparency;
    color.rgb += (specular * sunSpecular.rgb + rainSpecular) * fogScale;

    if (u.flags.z != 0 && hasOpaque)
    {
        // Wobbly water: fade hard into the refraction at extremely low depth, wobbling with the normal map.
        const float3 normalShoreRippleRain
            = normalMap.sample(normalSampler, normalCoords(UV, 2.0, 2.7, -1.0 * time, 0.05, 0.1, normal3)).rgb - 0.5
            + normalMap.sample(normalSampler, normalCoords(UV, 2.0, 2.7, time, 0.04, -0.13, normal4)).rgb - 0.5;
        const float viewFactor = mix(abs(viewDirection.z), 1.0, 0.2);
        const float verticalWaterDepth = realWaterDepth * viewFactor; // an estimate
        float shoreOffset = verticalWaterDepth
            - (normal2.r + mix(0.0, normalShoreRippleRain.r, rainIntensity) + 0.15) * 8.0;
        const float fuzzFactor = min(1.0, 1000.0 / surfaceDepth) * viewFactor;
        shoreOffset *= fuzzFactor;
        shoreOffset = clamp(mix(shoreOffset, 1.0, clamp(linearDepth / WOBBLY_SHORE_FADE_DISTANCE, 0.0, 1.0)), 0.0, 1.0);
        color.rgb = mix(rawRefraction, color.rgb, shoreOffset);
    }

    return color;
}
