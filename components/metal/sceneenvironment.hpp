#ifndef OPENMW_COMPONENTS_METAL_SCENEENVIRONMENT_H
#define OPENMW_COMPONENTS_METAL_SCENEENVIRONMENT_H

#include <osg/Vec4f>

namespace Metal
{
    /// Per-frame lighting and fog parameters that the game computes outside the scene graph.
    struct SceneEnvironment
    {
        /// World space; w is 0 for a directional light.
        osg::Vec4f mSunPosition{ 0.f, 0.f, 1.f, 0.f };
        osg::Vec4f mSunDiffuse{ 0.f, 0.f, 0.f, 1.f };
        osg::Vec4f mSunAmbient{ 0.f, 0.f, 0.f, 1.f };
        osg::Vec4f mFogColor{ 0.f, 0.f, 0.f, 1.f };
        float mFogStart = 0.f;
        float mFogEnd = 1.f;
    };
}

#endif
