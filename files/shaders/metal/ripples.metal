#include <metal_stdlib>

#include "shaderinterface.h"

using namespace metal;

// The water ripple simulation's fragment passes, as files/shaders/compatibility/ripples_blobber.frag and
// ripples_simulate.frag. The targets keep OpenGL's row order, so a fragment's position is OpenGL's gl_FragCoord.

struct FullscreenOut
{
    float4 position [[position]];
};

vertex FullscreenOut rippleVertex(uint vertexId [[vertex_id]])
{
    // A triangle covering the target
    const float2 corner = float2((vertexId << 1) & 2, vertexId & 2);
    FullscreenOut out;
    out.position = float4(corner * 2.0 - 1.0, 0.0, 1.0);
    return out;
}

// From lib/water/ripples.glsl
static float getTemporalWaveSizeMultiplier(float time)
{
    return 1.0 + 0.055 * sin(16.0 * time) + 0.065 * sin(12.87645 * time);
}

static float4 applySprings(float4 samplerData, float4 n, float4 n2)
{
    float4 storage = float4(0.0, samplerData.r, 0.0, 0.0);

    // Tweaked to look most like water, not a physically accurate simulation
    const float a = 0.28;
    const float udamp = 0.04;
    const float vdamp = 0.04;

    // The 2D wave equation with dampening. Without a continuous impulse, ripples fade.
    const float nsum = n.x + n.y + n.z + n.w;
    storage.r = a * nsum + ((2.0 - udamp - vdamp) - 4.0 * a) * samplerData.r - (1.0 - vdamp) * samplerData.g;

    // The normal goes in blue and alpha.
    storage.ba = 2.0 * (n.xz - n.yw) + 0.5 * (n2.xz - n2.yw);

    return storage;
}

constexpr sampler rippleSampler(filter::linear, address::clamp_to_border, border_color::transparent_black);

fragment float4 rippleBlobber(FullscreenOut in [[stage_in]], constant RippleUniforms& u [[buffer(0)]],
    texture2d<float> imageIn [[texture(0)]])
{
    const float size = float(imageIn.get_width());
    const float2 offset = u.params.xy;
    float4 color = imageIn.sample(rippleSampler, (in.position.xy + offset) / size);
    const float wavesizeMultiplier = getTemporalWaveSizeMultiplier(u.params.z);
    const int count = int(u.params.w);
    for (int i = 0; i < count; ++i)
    {
        const float3 position = u.positions[i].xyz;
        const float wavesize = wavesizeMultiplier * position.z;
        const float displace
            = clamp(0.2 * abs(length((position.xy + offset) - in.position.xy) / wavesize - 1.0) + 0.8, 0.0, 1.0);
        color.rg = mix(float2(-1.0), color.rg, displace);
    }
    return color;
}

fragment float4 rippleSimulate(FullscreenOut in [[stage_in]], texture2d<float> imageIn [[texture(0)]])
{
    const float size = float(imageIn.get_width());
    const float2 uv = in.position.xy / size;
    const float pixelSize = 1.0 / size;
    const float oneOffset = pixelSize;
    const float oneAndHalfOffset = 1.5 * pixelSize;

    const float4 n = float4(imageIn.sample(rippleSampler, uv + float2(oneOffset, 0.0)).r,
        imageIn.sample(rippleSampler, uv + float2(-oneOffset, 0.0)).r,
        imageIn.sample(rippleSampler, uv + float2(0.0, oneOffset)).r,
        imageIn.sample(rippleSampler, uv + float2(0.0, -oneOffset)).r);

    const float4 n2 = float4(imageIn.sample(rippleSampler, uv + float2(oneAndHalfOffset, 0.0)).r,
        imageIn.sample(rippleSampler, uv + float2(-oneAndHalfOffset, 0.0)).r,
        imageIn.sample(rippleSampler, uv + float2(0.0, oneAndHalfOffset)).r,
        imageIn.sample(rippleSampler, uv + float2(0.0, -oneAndHalfOffset)).r);

    return applySprings(imageIn.sample(rippleSampler, uv), n, n2);
}
