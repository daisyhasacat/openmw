#ifndef OPENMW_COMPONENTS_SCENEUTIL_PORTALTRANSFORM_H
#define OPENMW_COMPONENTS_SCENEUTIL_PORTALTRANSFORM_H

#include <cmath>
#include <stdexcept>

#include <osg/Matrixd>
#include <osg/Quat>
#include <osg/Vec3d>

namespace SceneUtil
{
    /// A rigid mapping between two portal coordinate systems. Row-vector convention, local +Y is the front.
    /// Simulation and rendering use inverse mappings; neither scales velocity or introduces an exit displacement.
    class PortalTransform
    {
    public:
        static osg::Matrixd frame(const osg::Vec3d& position, const osg::Quat& orientation)
        {
            const double length = orientation.length();
            if (!std::isfinite(length) || length <= 0)
                throw std::invalid_argument("Portal orientation must be a finite nonzero quaternion");
            for (unsigned i = 0; i < 3; ++i)
                if (!std::isfinite(position[i]))
                    throw std::invalid_argument("Portal position must be finite");
            const osg::Quat normalized = orientation / length;
            return osg::Matrixd::rotate(normalized) * osg::Matrixd::translate(position);
        }

        PortalTransform(const osg::Matrixd& source, const osg::Matrixd& destination)
            : mMovement(osg::Matrixd::inverse(source) * osg::Matrixd::rotate(osg::PI, osg::Vec3d(0, 0, 1))
                  * destination)
            , mView(osg::Matrixd::inverse(mMovement))
        {
        }

        osg::Vec3d point(const osg::Vec3d& value) const { return value * mMovement; }
        osg::Vec3d direction(const osg::Vec3d& value) const
        {
            return osg::Matrixd::transform3x3(value, mMovement);
        }
        osg::Matrixd pose(const osg::Matrixd& value) const { return value * mMovement; }
        const osg::Matrixd& movement() const { return mMovement; }
        const osg::Matrixd& view() const { return mView; }

    private:
        osg::Matrixd mMovement;
        osg::Matrixd mView;
    };
}

#endif
