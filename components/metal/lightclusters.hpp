#ifndef OPENMW_COMPONENTS_METAL_LIGHTCLUSTERS_H
#define OPENMW_COMPONENTS_METAL_LIGHTCLUSTERS_H

#include <cstdint>
#include <optional>
#include <vector>

#include <osg/Matrixd>

#include <components/sceneutil/clusteredlighting.hpp>

namespace Metal
{
    // As the OpenGL clustered lighting's default SceneUtil::LightSettings::mClusteredGridSize
    constexpr int sClusterGridX = 16;
    constexpr int sClusterGridY = 8;
    constexpr int sClusterGridZ = 24;
    constexpr std::size_t sNumClusters = sClusterGridX * sClusterGridY * sClusterGridZ;

    /// Point lights binned into the clusters of a view frustum: sClusterGridX by sClusterGridY screen tiles, each
    /// split into sClusterGridZ depth slices spaced logarithmically between near and far.
    struct LightClusterData
    {
        float mNear = 0.f;
        float mFar = 0.f;
        // sClusterGridZ / log(far / near): a view depth's slice is log(depth / near) * mSliceScale.
        float mSliceScale = 0.f;
        // Per cluster, its offset into mIndices and its light count. Cluster x + y * X + z * X * Y is at index
        // 2 * that.
        std::vector<std::uint32_t> mGrid;
        // Indices into the light list, grouped by cluster
        std::vector<std::uint32_t> mIndices;
    };

    /// Bins view-space lights by their bounding spheres. screenProjection maps view space to the clip space whose
    /// x and y the shader turns into tiles; projection is the same without any render target flip, and must be a
    /// perspective projection. Returns nothing when no light reaches a cluster.
    std::optional<LightClusterData> binLightClusters(const std::vector<SceneUtil::PointLight>& lights,
        const osg::Matrixd& projection, const osg::Matrixd& screenProjection, float clusterFar);
}

#endif
