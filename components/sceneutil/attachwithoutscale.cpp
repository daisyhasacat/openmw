#include "attachwithoutscale.hpp"

#include <algorithm>

#include <osg/MatrixTransform>

#include "positionattitudetransform.hpp"

namespace SceneUtil
{
    AttachWithoutScale::AttachWithoutScale(PositionAttitudeTransform* root)
        : mRoot(root)
    {
    }

    void AttachWithoutScale::operator()(osg::MatrixTransform* node, osg::NodeVisitor* visitor)
    {
        osg::Matrix correction;
        const osg::NodePath& path = visitor->getNodePath();
        const auto root = std::find(path.begin(), path.end(), mRoot.get());
        if (mRoot.valid() && root != path.end())
        {
            const osg::Vec3f& scale = mRoot->getScale();
            if (scale.x() != 0 && scale.y() != 0 && scale.z() != 0)
            {
                // The correction is below the hand bone. Express the root's inverse scale in that bone's axes
                // so nonuniform race height/weight does not distort a rotated weapon. Leave the hand's position
                // scaled with the actor, and preserve the weapon's own model transforms and animation.
                const osg::NodePath bonePath(root + 1, path.end() - 1);
                osg::Matrix bone = osg::computeLocalToWorld(bonePath);
                bone.setTrans(0, 0, 0);
                osg::Matrix inverseBone;
                if (inverseBone.invert(bone))
                    correction
                        = bone * osg::Matrix::scale(1.0 / scale.x(), 1.0 / scale.y(), 1.0 / scale.z()) * inverseBone;
            }
        }
        node->setMatrix(correction);
        traverse(node, visitor);
    }
}
