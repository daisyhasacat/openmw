#version 450

// Interim world shader for the Metal renderer: one directional light, fog, a diffuse texture and the sky passes.
// DrawUniforms must match Metal::DrawUniforms in components/metal/scenerenderer.mm.

layout(location = 0) in vec3 inPosition;
layout(location = 1) in vec3 inNormal;
layout(location = 2) in vec4 inColor;
layout(location = 3) in vec2 inTexCoord;
// The second texture coordinate set, or the first one again when a mesh has only one
layout(location = 4) in vec2 inTexCoord1;

layout(std140, set = 0, binding = 0) uniform DrawUniforms
{
    mat4 modelViewProjection;
    mat4 modelView;
    mat4 diffuseTexMatrix;
    mat4 blendMapTexMatrix;
    vec4 materialDiffuse;
    vec4 materialAmbient;
    vec4 materialEmission;
    vec4 materialParams;
    vec4 sunDirection;
    vec4 sunDiffuse;
    vec4 sunAmbient;
    vec4 fogColor;
    vec4 fogRange;
    vec4 alphaTest;
    vec4 skyColor;
    vec4 skyParams;
    vec4 moonBlend;
    vec4 atmosphereFade;
    vec4 portalExitPlane;
    vec4 portalBodyPlane;
    ivec4 flags;
    ivec4 flags2;
}
u;

layout(location = 0) out vec2 passTexCoord;
layout(location = 1) out vec4 passColor;
layout(location = 2) out vec3 passViewNormal;
layout(location = 3) out vec3 passViewPosition;
layout(location = 4) out vec2 passBlendMapTexCoord;
layout(location = 5) out vec4 passPortalPosition;

void main()
{
    // The CPU projection already maps depth to Metal's reversed [w, 0] range.
    gl_Position = u.modelViewProjection * vec4(inPosition, 1.0);
    passPortalPosition = gl_Position;
    // Reversed depth: retain portal coverage inside the near plane until the camera crosses the opening.
    if (u.flags2.w != 0)
        gl_Position.z = min(gl_Position.z, gl_Position.w);
    passTexCoord = (u.diffuseTexMatrix * vec4(inTexCoord, 0.0, 1.0)).xy;
    passBlendMapTexCoord = (u.blendMapTexMatrix * vec4(inTexCoord1, 0.0, 1.0)).xy;
    passColor = inColor;
    passViewNormal = (u.modelView * vec4(inNormal, 0.0)).xyz;
    passViewPosition = (u.modelView * vec4(inPosition, 1.0)).xyz;
}
