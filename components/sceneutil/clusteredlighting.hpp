#ifndef OPENMW_COMPONENTS_SCENEUTIL_CLUSTEREDLIGHTING_HPP
#define OPENMW_COMPONENTS_SCENEUTIL_CLUSTEREDLIGHTING_HPP

#include <cstdint>
#include <vector>

#include <osg/Object>
#include <osg/Vec4f>

namespace SceneUtil
{
    struct Cluster
    {
        osg::Vec4f mMinPoint;
        osg::Vec4f mMaxPoint;
    };

    struct LightGrid
    {
        std::uint32_t mOffset;
        std::uint32_t mCount;
    };

    struct PointLight
    {
        osg::Vec4f mPosition;
        osg::Vec4f mDiffuse;
        osg::Vec4f mAmbient;
        osg::Vec4f mSpecular;
        float mConstant;
        float mLinear;
        float mQuadratic;
        float mRadius;
    };

    /// The point lights a camera sees in a frame, in its view space. With the Metal renderer, the LightManager
    /// publishes them as the user data of the StateSet it pushes, and the renderer bins them into clusters itself.
    class ViewPointLights : public osg::Object
    {
    public:
        META_Object(SceneUtil, ViewPointLights)

        ViewPointLights() = default;

        ViewPointLights(const ViewPointLights& copy, const osg::CopyOp& copyop)
            : osg::Object(copy, copyop)
            , mLights(copy.mLights)
            , mClusterFar(copy.mClusterFar)
        {
        }

        std::vector<PointLight> mLights;
        // Lights fade out before this view distance.
        float mClusterFar = 0.f;
    };
}

#endif
