#include <metal_stdlib>

#include "shaderinterface.h"

using namespace metal;

// The Metal renderer's own passes around the post-processing chain, whose techniques are translated from GLSL at
// runtime. Techniques read their inputs in OpenGL's row order, bottom row first, while the scene renders top-down.

constant bool sPrepareNormals [[function_constant(MetalFunctionConstantPrepareNormals)]];

struct PostVertexOut
{
    float4 position [[position]];
};

vertex PostVertexOut postVertex(uint vertexId [[vertex_id]])
{
    // A triangle covering the target
    const float2 corner = float2((vertexId << 1) & 2, vertexId & 2);
    PostVertexOut out;
    out.position = float4(corner * 2.0 - 1.0, 0.0, 1.0);
    return out;
}

struct PrepareOut
{
    float4 color [[color(0)]];
    // OpenGL's window depth, which the techniques' omw_GetDepth reads
    float depth [[color(1)]];
    float4 normals [[color(2), function_constant(sPrepareNormals)]];
};

// Copies the scene, its depth and normals into the techniques' inputs, flipping the rows.
fragment PrepareOut postPrepare(PostVertexOut in [[stage_in]], texture2d<float> color [[texture(0)]],
    depth2d<float> depth [[texture(1)]],
    texture2d<float> normals [[texture(2), function_constant(sPrepareNormals)]])
{
    const uint2 target = uint2(in.position.xy);
    const uint2 source = uint2(target.x, color.get_height() - 1 - target.y);
    PrepareOut out;
    out.color = color.read(source);
    // Metal's reversed depth back to OpenGL's convention
    out.depth = 1.0 - depth.read(source);
    if (sPrepareNormals)
        out.normals = normals.read(source);
    return out;
}

// From compatibility/luminance and lib/luminance/constants.glsl
constant float minLog = -9.0;
constant float maxLog = 4.0;
constant float logLumRange = maxLog - minLog;
constant float invLogLumRange = 1.0 / logLumRange;
constant float epsilon = 0.004;

constexpr sampler linearClamp(filter::linear, mip_filter::linear, address::clamp_to_edge);

fragment float4 postLuminance(PostVertexOut in [[stage_in]], texture2d<float> scene [[texture(0)]],
    constant float2& targetSize [[buffer(0)]])
{
    const float lum = max(dot(scene.sample(linearClamp, in.position.xy / targetSize).rgb, float3(0.2126, 0.7152, 0.0722)),
        epsilon);
    return float4(clamp((log2(lum) - minLog) * invLogLumRange, 0.0, 1.0), 0.0, 0.0, 1.0);
}

// x: seconds since the previous frame, y: exposure adaptation rate
fragment float4 postResolveLuminance(PostVertexOut in [[stage_in]], texture2d<float> luminance [[texture(0)]],
    texture2d<float> previous [[texture(1)]], constant float2& params [[buffer(0)]])
{
    // The smallest mip level holds the average.
    const float currentLum = luminance.sample(linearClamp, float2(0.5), level(float(luminance.get_num_mip_levels() - 1))).r;
    const float previousLum = previous.read(uint2(0)).r;
    const float averageLum = exp2(currentLum * logLumRange + minLog);
    return float4(previousLum + (averageLum - previousLum) * (1.0 - exp(-params.x * params.y)), 0.0, 0.0, 1.0);
}

// Shows a texture in OpenGL's row order on the screen.
// Stretches the scene, drawn at a lower resolution, over the screen before the GUI is drawn at full resolution.
fragment float4 presentScaled(
    PostVertexOut in [[stage_in]], texture2d<float> source [[texture(0)]], constant float2& inverseTargetSize [[buffer(0)]])
{
    constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
    return source.sample(linearSampler, in.position.xy * inverseTargetSize);
}

// Renderer::setOverlay's image over the scene. Hidden where the scene is nearer than depth, the depth of the
// overlay's subject in reversed depth (0: never hidden).
struct OverlayParams
{
    float2 inverseTargetSize;
    float depth;
    float padding;
};

fragment float4 overlayFragment(PostVertexOut in [[stage_in]], texture2d<float> source [[texture(0)]],
    depth2d<float> sceneDepth [[texture(1)]], constant OverlayParams& params [[buffer(0)]])
{
    constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
    constexpr sampler nearestSampler(filter::nearest, address::clamp_to_edge);
    const float2 uv = in.position.xy * params.inverseTargetSize;
    if (params.depth > 0.0 && sceneDepth.sample(nearestSampler, uv) > params.depth)
        discard_fragment();
    return source.sample(linearSampler, uv);
}

fragment float4 postPresent(PostVertexOut in [[stage_in]], texture2d<float> source [[texture(0)]])
{
    const uint2 target = uint2(in.position.xy);
    return source.read(uint2(target.x, source.get_height() - 1 - target.y));
}
