#include "lightclusters.hpp"

#include <algorithm>
#include <cmath>

#include <osg/Vec2d>
#include <osg/Vec3d>
#include <osg/Vec4d>

namespace Metal
{
    namespace
    {
        // The clusters a light's bounding sphere may touch, as inclusive ranges. Empty when it touches none.
        struct ClusterRange
        {
            int mMinX = 0, mMaxX = -1, mMinY = 0, mMaxY = -1, mMinZ = 0, mMaxZ = -1;

            template <class Function>
            void forEach(Function&& function) const
            {
                for (int z = mMinZ; z <= mMaxZ; ++z)
                    for (int y = mMinY; y <= mMaxY; ++y)
                        for (int x = mMinX; x <= mMaxX; ++x)
                            function(
                                static_cast<std::size_t>(x + y * sClusterGridX + z * sClusterGridX * sClusterGridY));
            }
        };

        int toTile(double ndc, int size)
        {
            return std::clamp(static_cast<int>(std::floor((ndc * 0.5 + 0.5) * size)), 0, size - 1);
        }
    }

    std::optional<LightClusterData> binLightClusters(const std::vector<SceneUtil::PointLight>& lights,
        const osg::Matrixd& projection, const osg::Matrixd& screenProjection, float clusterFar)
    {
        double fovy, aspectRatio, near, far;
        if (lights.empty() || !projection.getPerspective(fovy, aspectRatio, near, far) || near <= 0)
            return std::nullopt;

        LightClusterData data;
        data.mNear = static_cast<float>(near);
        data.mFar = std::max(clusterFar, data.mNear * 2.f);
        data.mSliceScale = sClusterGridZ / std::log(data.mFar / data.mNear);
        const auto toSlice = [&](float depth) {
            return std::clamp(static_cast<int>(std::log(depth / data.mNear) * data.mSliceScale), 0, sClusterGridZ - 1);
        };

        std::vector<ClusterRange> ranges(lights.size());
        std::vector<std::uint32_t> counts(sNumClusters, 0);
        std::size_t total = 0;
        for (std::size_t i = 0; i < lights.size(); ++i)
        {
            const SceneUtil::PointLight& light = lights[i];
            const osg::Vec3d center(light.mPosition.x(), light.mPosition.y(), light.mPosition.z());
            const float radius = light.mRadius;
            const float depth = static_cast<float>(-center.z());
            if (radius <= 0.f || depth + radius <= data.mNear || depth - radius >= data.mFar)
                continue;

            ClusterRange range;
            range.mMinZ = toSlice(std::max(depth - radius, data.mNear));
            range.mMaxZ = toSlice(std::min(depth + radius, data.mFar));
            if (depth - radius <= data.mNear)
            {
                // The sphere reaches the camera, so its projection may cover the whole screen.
                range.mMaxX = sClusterGridX - 1;
                range.mMaxY = sClusterGridY - 1;
            }
            else
            {
                // Project the corners of the sphere's bounding box, which all lie in front of the camera.
                osg::Vec2d minimum(1.0, 1.0);
                osg::Vec2d maximum(-1.0, -1.0);
                bool first = true;
                for (int corner = 0; corner < 8; ++corner)
                {
                    const osg::Vec3d offset(
                        corner & 1 ? radius : -radius, corner & 2 ? radius : -radius, corner & 4 ? radius : -radius);
                    const osg::Vec4d clip = osg::Vec4d(center + offset, 1.0) * screenProjection;
                    const osg::Vec2d ndc(clip.x() / clip.w(), clip.y() / clip.w());
                    minimum = first ? ndc : osg::Vec2d(std::min(minimum.x(), ndc.x()), std::min(minimum.y(), ndc.y()));
                    maximum = first ? ndc : osg::Vec2d(std::max(maximum.x(), ndc.x()), std::max(maximum.y(), ndc.y()));
                    first = false;
                }
                if (maximum.x() < -1 || minimum.x() > 1 || maximum.y() < -1 || minimum.y() > 1)
                    continue;
                range.mMinX = toTile(minimum.x(), sClusterGridX);
                range.mMaxX = toTile(maximum.x(), sClusterGridX);
                range.mMinY = toTile(minimum.y(), sClusterGridY);
                range.mMaxY = toTile(maximum.y(), sClusterGridY);
            }

            range.forEach([&](std::size_t cluster) {
                ++counts[cluster];
                ++total;
            });
            ranges[i] = range;
        }
        if (total == 0)
            return std::nullopt;

        data.mGrid.resize(sNumClusters * 2);
        std::uint32_t offset = 0;
        for (std::size_t cluster = 0; cluster < sNumClusters; ++cluster)
        {
            data.mGrid[cluster * 2] = offset;
            data.mGrid[cluster * 2 + 1] = counts[cluster];
            offset += counts[cluster];
            counts[cluster] = 0;
        }

        data.mIndices.resize(total);
        for (std::size_t i = 0; i < ranges.size(); ++i)
            ranges[i].forEach([&](std::size_t cluster) {
                data.mIndices[data.mGrid[cluster * 2] + counts[cluster]++] = static_cast<std::uint32_t>(i);
            });

        return data;
    }
}
