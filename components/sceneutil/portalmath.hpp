#ifndef OPENMW_COMPONENTS_SCENEUTIL_PORTALMATH_H
#define OPENMW_COMPONENTS_SCENEUTIL_PORTALMATH_H

#include "portaltransform.hpp"

#include <algorithm>
#include <cmath>
#include <optional>
#include <osg/Matrix>
#include <osg/Plane>
#include <osg/Vec2>
#include <vector>

namespace SceneUtil
{
    inline osg::Matrix portalFrame(const osg::Vec3f& position, float yaw)
    {
        return PortalTransform::frame(osg::Vec3d(position), osg::Quat(-yaw, osg::Vec3d(0, 0, 1)));
    }

    // Transform destination-world geometry into entrance-world space. OSG uses row vectors.
    inline osg::Matrix portalViewTransform(const osg::Matrix& entrance, const osg::Matrix& exit)
    {
        return PortalTransform(entrance, exit).view();
    }

    inline bool portalContains(const osg::Vec2f& point, const std::vector<osg::Vec2f>& triangles)
    {
        auto side = [](const osg::Vec2f& a, const osg::Vec2f& b, const osg::Vec2f& p) {
            return (b.x() - a.x()) * (p.y() - a.y()) - (b.y() - a.y()) * (p.x() - a.x());
        };
        for (std::size_t i = 0; i + 2 < triangles.size(); i += 3)
        {
            const auto& a = triangles[i];
            const auto& b = triangles[i + 1];
            const auto& c = triangles[i + 2];
            if (side(a, b, c) == 0)
                continue;
            const float ab = side(a, b, point), bc = side(b, c, point), ca = side(c, a, point);
            if ((ab >= 0 && bc >= 0 && ca >= 0) || (ab <= 0 && bc <= 0 && ca <= 0))
                return true;
        }
        return false;
    }

    // Return the first front-to-back intersection, in segment coordinates.
    inline std::optional<float> portalCrossing(const osg::Vec3f& from, const osg::Vec3f& to,
        const osg::Matrix& entrance, const osg::Vec2f& size, const std::vector<osg::Vec2f>& triangles = {})
    {
        const osg::Matrix inverse = osg::Matrix::inverse(entrance);
        const osg::Vec3f a = from * inverse;
        const osg::Vec3f b = to * inverse;
        // A sweep ending exactly on the plane still belongs to the source. The next negative step crosses,
        // including when the body starts on the plane. No time-based lockout or positional exit push is needed.
        if (a.y() < 0 || b.y() >= 0)
            return std::nullopt;
        const float t = a.y() / (a.y() - b.y());
        const osg::Vec3f hit = a + (b - a) * t;
        if (std::abs(hit.x()) >= size.x() * 0.5f || std::abs(hit.z()) >= size.y() * 0.5f)
            return std::nullopt;
        if (!triangles.empty() && !portalContains(osg::Vec2f(hit.x(), hit.z()), triangles))
            return std::nullopt;
        return t;
    }

    // First-person aperture tests use a horizontal eye-height segment. Using
    // the actor's feet can put the intersection below a raised opening even
    // though the animated eye is already through it.
    inline osg::Vec3f portalCameraOwnerAtEyeHeight(const osg::Vec3f& owner, const osg::Vec3f& eye)
    {
        return { owner.x(), owner.y(), eye.z() };
    }

    // The eye can cross before (or remain behind after) the owning body. Render
    // from the eye's space without moving the gameplay entity a second time.
    inline std::optional<osg::Matrixd> portalCameraTransform(const osg::Vec3f& owner, const osg::Vec3f& eye,
        const osg::Matrix& entrance, const osg::Matrix& exit, const osg::Vec2f& size)
    {
        if (!portalCrossing(owner, eye, entrance, size))
            return std::nullopt;
        return PortalTransform(entrance, exit).movement();
    }

    // Smoothly remove the third-person vertical offset near an opening, then
    // restore it as the eye clears the plane. No frame-count or traversal timer.
    inline double portalCameraHeightBlend(double eyeDistance, double approachDistance)
    {
        const double t = std::clamp(std::abs(eyeDistance) / std::max(approachDistance, 1.0), 0.0, 1.0);
        return t * t * (3.0 - 2.0 * t);
    }

    inline osg::Plane portalExitPlane(const osg::Matrix& exit)
    {
        osg::Plane plane(osg::Vec3d(0, 1, 0), osg::Vec3d(0, 0, 0));
        plane.transform(exit);
        return plane;
    }

    // Project a world-aligned body's half extents onto an upright portal frame.
    inline osg::Vec3f portalHalfExtents(const osg::Vec3f& halfExtents, float yaw)
    {
        const float c = std::abs(std::cos(yaw));
        const float s = std::abs(std::sin(yaw));
        return { c * halfExtents.x() + s * halfExtents.y(), s * halfExtents.x() + c * halfExtents.y(),
            halfExtents.z() };
    }

    inline bool portalFits(const osg::Vec3f& center, const osg::Vec3f& halfExtents, const osg::Vec2f& size)
    {
        return std::abs(center.x()) + halfExtents.x() <= size.x() * 0.5f
            && std::abs(center.z()) + halfExtents.z() <= size.y() * 0.5f;
    }

    // Whether a point in a portal's frame lies within its aperture: the mesh
    // outline's triangles for a shaped (surface-bound) portal, else its rectangle.
    inline bool portalApertureContains(
        const osg::Vec3f& local, const osg::Vec2f& size, const std::vector<osg::Vec2f>& triangles)
    {
        if (triangles.empty())
            return portalFits(local, osg::Vec3f(), size);
        return portalContains(osg::Vec2f(local.x(), local.z()), triangles);
    }

    // The same point seen from the other end of a reciprocal pair: the frames
    // are joined by a half-turn about the vertical axis.
    inline osg::Vec3f portalExitLocal(const osg::Vec3f& local)
    {
        return { -local.x(), -local.y(), local.z() };
    }

    inline osg::Vec3f portalBodyHalfExtents(const osg::Vec3f& halfExtents, float yaw, bool cylindrical)
    {
        if (!cylindrical)
            return portalHalfExtents(halfExtents, yaw);
        // A circular cylinder's radius does not grow when the portal is rotated.
        const float radius = std::max(halfExtents.x(), halfExtents.y());
        return { radius, radius, halfExtents.z() };
    }

    inline bool portalBodyStraddles(float ownerDistance, float visualCenterDistance, float visualHalfDepth)
    {
        return ownerDistance >= -0.0001f && std::abs(visualCenterDistance) <= visualHalfDepth;
    }

    // Check both ends of the interval during which the body overlaps the plane.
    // Checking only the center crossing misses fast diagonal frame collisions.
    inline bool portalSweepFits(
        const osg::Vec3f& from, const osg::Vec3f& to, const osg::Vec3f& halfExtents, const osg::Vec2f& size)
    {
        float first = 0, last = 1;
        const float dy = to.y() - from.y();
        if (dy == 0)
        {
            if (std::abs(from.y()) > halfExtents.y())
                return true;
        }
        else
        {
            const float a = (-halfExtents.y() - from.y()) / dy;
            const float b = (halfExtents.y() - from.y()) / dy;
            first = std::max(first, std::min(a, b));
            last = std::min(last, std::max(a, b));
            if (first > last)
                return true;
        }
        return portalFits(from + (to - from) * first, halfExtents, size)
            && portalFits(from + (to - from) * last, halfExtents, size);
    }

    // Vertices of the swept box clipped to the back of the entrance plane.
    // All corner-pair intersections are safe: their convex hull is exactly the
    // intersection of the swept convex box with the Y <= 0 half-space.
    inline std::vector<osg::Vec3f> portalClippedSweep(
        const osg::Vec3f& from, const osg::Vec3f& to, const osg::Vec3f& halfExtents)
    {
        std::vector<osg::Vec3f> corners;
        for (const auto& center : { from, to })
            for (int i = 0; i < 8; ++i)
                corners.push_back(center
                    + osg::Vec3f((i & 1) ? halfExtents.x() : -halfExtents.x(),
                        (i & 2) ? halfExtents.y() : -halfExtents.y(), (i & 4) ? halfExtents.z() : -halfExtents.z()));
        std::vector<osg::Vec3f> result;
        for (const auto& point : corners)
            if (point.y() <= 0)
                result.push_back(point);
        for (std::size_t i = 0; i < corners.size(); ++i)
            for (std::size_t j = i + 1; j < corners.size(); ++j)
            {
                const auto& a = corners[i];
                const auto& b = corners[j];
                if ((a.y() < 0 && b.y() > 0) || (b.y() < 0 && a.y() > 0))
                {
                    auto point = a + (b - a) * (a.y() / (a.y() - b.y()));
                    point.y() = 0;
                    result.push_back(point);
                }
            }
        return result;
    }
}
#endif
