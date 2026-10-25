#include <metal_stdlib>

using namespace metal;

// MyGUI vertices, already in clip space. Attribute numbers follow OSG's attribute aliasing, as in core/gui.vert.
struct GuiVertexIn
{
    float3 position [[attribute(0)]];
    float4 color [[attribute(3)]];
    float2 texCoord [[attribute(8)]];
};

struct GuiVertexOut
{
    float4 position [[position]];
    float4 color;
    float2 texCoord;
};

vertex GuiVertexOut guiVertex(GuiVertexIn in [[stage_in]])
{
    GuiVertexOut out;
    // OpenGL clip depth [-w, w] maps to Metal's [0, w].
    out.position = float4(in.position.xy, (in.position.z + 1.0) * 0.5, 1.0);
    out.color = in.color;
    out.texCoord = in.texCoord;
    return out;
}

fragment float4 guiFragment(GuiVertexOut in [[stage_in]], texture2d<float> diffuseMap [[texture(0)]],
    sampler diffuseSampler [[sampler(0)]])
{
    return diffuseMap.sample(diffuseSampler, in.texCoord) * in.color;
}
