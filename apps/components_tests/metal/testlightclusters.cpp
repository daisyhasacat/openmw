#include <components/metal/lightclusters.hpp>

#include <gtest/gtest.h>

#include <algorithm>
#include <cmath>

namespace
{
    using namespace Metal;

    const osg::Matrixd sProjection = osg::Matrixd::perspective(60, 2, 1, 81920);

    SceneUtil::PointLight makeLight(const osg::Vec3f& viewPosition, float radius)
    {
        SceneUtil::PointLight light{};
        light.mPosition = osg::Vec4f(viewPosition, 1.f);
        light.mRadius = radius;
        return light;
    }

    std::size_t clusterIndex(int x, int y, int z)
    {
        return static_cast<std::size_t>(x + y * sClusterGridX + z * sClusterGridX * sClusterGridY);
    }

    std::uint32_t count(const LightClusterData& data, int x, int y, int z)
    {
        return data.mGrid[clusterIndex(x, y, z) * 2 + 1];
    }

    int slice(const LightClusterData& data, float depth)
    {
        return static_cast<int>(std::log(depth / data.mNear) * data.mSliceScale);
    }

    TEST(MetalLightClustersTest, places_a_light_ahead_in_the_center_tiles_at_its_depth)
    {
        const auto data = binLightClusters({ makeLight(osg::Vec3f(0, 0, -1000), 50) }, sProjection, sProjection, 8192);
        ASSERT_TRUE(data);
        EXPECT_FLOAT_EQ(data->mNear, 1);
        EXPECT_FLOAT_EQ(data->mFar, 8192);

        const int z = slice(*data, 1000);
        EXPECT_EQ(count(*data, sClusterGridX / 2, sClusterGridY / 2, z), 1u);
        EXPECT_EQ(count(*data, 0, 0, z), 0u);
        EXPECT_EQ(count(*data, sClusterGridX / 2, sClusterGridY / 2, z + 2), 0u);
        EXPECT_EQ(count(*data, sClusterGridX / 2, sClusterGridY / 2, z - 2), 0u);
    }

    TEST(MetalLightClustersTest, skips_lights_behind_the_camera_beyond_the_far_plane_or_off_screen)
    {
        EXPECT_FALSE(binLightClusters({ makeLight(osg::Vec3f(0, 0, 500), 100) }, sProjection, sProjection, 8192));
        EXPECT_FALSE(binLightClusters({ makeLight(osg::Vec3f(0, 0, -9000), 100) }, sProjection, sProjection, 8192));
        EXPECT_FALSE(binLightClusters({ makeLight(osg::Vec3f(5000, 0, -1000), 100) }, sProjection, sProjection, 8192));
        EXPECT_FALSE(binLightClusters({ makeLight(osg::Vec3f(0, 0, -1000), 0) }, sProjection, sProjection, 8192));
        EXPECT_FALSE(binLightClusters({}, sProjection, sProjection, 8192));
    }

    TEST(MetalLightClustersTest, covers_every_tile_for_a_light_around_the_camera)
    {
        const auto data = binLightClusters({ makeLight(osg::Vec3f(0, 0, 0), 200) }, sProjection, sProjection, 8192);
        ASSERT_TRUE(data);
        for (int y = 0; y < sClusterGridY; ++y)
            for (int x = 0; x < sClusterGridX; ++x)
                EXPECT_EQ(count(*data, x, y, 0), 1u) << x << ' ' << y;
        EXPECT_EQ(count(*data, 0, 0, slice(*data, 400)), 0u);
    }

    TEST(MetalLightClustersTest, requires_a_perspective_projection)
    {
        const osg::Matrixd orthographic = osg::Matrixd::ortho(-100, 100, -100, 100, 1, 1000);
        EXPECT_FALSE(binLightClusters({ makeLight(osg::Vec3f(0, 0, -100), 50) }, orthographic, orthographic, 8192));
    }

    TEST(MetalLightClustersTest, packs_each_clusters_lights_contiguously)
    {
        const auto data
            = binLightClusters({ makeLight(osg::Vec3f(0, 0, -1000), 50), makeLight(osg::Vec3f(0, 0, -1010), 50) },
                sProjection, sProjection, 8192);
        ASSERT_TRUE(data);
        const std::size_t cluster = clusterIndex(sClusterGridX / 2, sClusterGridY / 2, slice(*data, 1005));
        ASSERT_EQ(data->mGrid[cluster * 2 + 1], 2u);
        const std::uint32_t offset = data->mGrid[cluster * 2];
        EXPECT_NE(data->mIndices[offset], data->mIndices[offset + 1]);
        EXPECT_LT(std::max(data->mIndices[offset], data->mIndices[offset + 1]), 2u);

        std::size_t total = 0;
        for (std::size_t i = 0; i < sNumClusters; ++i)
        {
            EXPECT_EQ(data->mGrid[i * 2], total);
            total += data->mGrid[i * 2 + 1];
        }
        EXPECT_EQ(total, data->mIndices.size());
    }

    TEST(MetalLightClustersTest, assigns_tiles_in_the_flipped_screen_space_of_render_targets)
    {
        const osg::Matrixd flipped = sProjection * osg::Matrixd::scale(1, -1, 1);
        const auto light = makeLight(osg::Vec3f(0, 500, -1000), 30);
        const auto upright = binLightClusters({ light }, sProjection, sProjection, 8192);
        const auto mirrored = binLightClusters({ light }, sProjection, flipped, 8192);
        ASSERT_TRUE(upright);
        ASSERT_TRUE(mirrored);
        const int z = slice(*upright, 1000);
        EXPECT_GT(count(*upright, sClusterGridX / 2, sClusterGridY - 1, z), 0u);
        EXPECT_EQ(count(*upright, sClusterGridX / 2, 0, z), 0u);
        EXPECT_GT(count(*mirrored, sClusterGridX / 2, 0, z), 0u);
        EXPECT_EQ(count(*mirrored, sClusterGridX / 2, sClusterGridY - 1, z), 0u);
    }
}
