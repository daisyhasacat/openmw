#ifndef OPENMW_COMPONENTS_SCENEUTIL_ATTACHWITHOUTSCALE_H
#define OPENMW_COMPONENTS_SCENEUTIL_ATTACHWITHOUTSCALE_H

#include <osg/observer_ptr>

#include "nodecallback.hpp"

namespace osg
{
    class MatrixTransform;
}

namespace SceneUtil
{
    class PositionAttitudeTransform;

    /// Keeps an attachment at its parent's position while cancelling the actor root's scale.
    class AttachWithoutScale : public NodeCallback<AttachWithoutScale, osg::MatrixTransform*>
    {
    public:
        explicit AttachWithoutScale(PositionAttitudeTransform* root);
        void operator()(osg::MatrixTransform* node, osg::NodeVisitor* visitor);

    private:
        osg::observer_ptr<PositionAttitudeTransform> mRoot;
    };
}

#endif
