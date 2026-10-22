#include <components/metal/depth.hpp>

#include <osg/Matrixf>
#include <osg/Vec4f>

#include <gtest/gtest.h>

namespace
{
    double projectDepth(const osg::Matrixd& projection, double distance)
    {
        const osg::Vec4d clip = osg::Vec4d(0, 0, -distance, 1) * projection;
        return clip.z() / clip.w();
    }

    TEST(MetalDepthTest, maps_perspective_near_to_one_and_far_to_zero)
    {
        const auto projection = Metal::reverseDepthProjection(osg::Matrixd::perspective(60, 1.6, 1, 81920));
        EXPECT_NEAR(projectDepth(projection, 1), 1, 1e-12);
        EXPECT_NEAR(projectDepth(projection, 81920), 0, 1e-12);
        EXPECT_GT(projectDepth(projection, 40000), projectDepth(projection, 40001));
    }

    TEST(MetalDepthTest, preserves_distant_surface_separation_in_float)
    {
        const osg::Matrixf projection
            = Metal::reverseDepthProjection(osg::Matrixd::perspective(60, 1.6, 1, 81920));
        const osg::Vec4f nearer = osg::Vec4f(0, 0, -40000, 1) * projection;
        const osg::Vec4f farther = osg::Vec4f(0, 0, -40001, 1) * projection;
        EXPECT_GT(nearer.z() / nearer.w(), farther.z() / farther.w());
    }

    TEST(MetalDepthTest, maps_orthographic_and_clip_space_passes)
    {
        const auto orthographic = Metal::reverseDepthProjection(osg::Matrixd::ortho(-1, 1, -1, 1, 1, 100));
        EXPECT_NEAR(projectDepth(orthographic, 1), 1, 1e-12);
        EXPECT_NEAR(projectDepth(orthographic, 100), 0, 1e-12);
        EXPECT_NEAR(projectDepth(Metal::reverseDepthProjection(osg::Matrixd::identity()), 0), 0.5, 1e-12);
    }
}
