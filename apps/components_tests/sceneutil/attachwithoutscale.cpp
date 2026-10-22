#include <components/sceneutil/attachwithoutscale.hpp>
#include <components/sceneutil/positionattitudetransform.hpp>

#include <osg/MatrixTransform>
#include <osgUtil/UpdateVisitor>

#include <gtest/gtest.h>

namespace
{
    struct AttachmentTest : testing::Test
    {
        osg::ref_ptr<SceneUtil::PositionAttitudeTransform> mActor = new SceneUtil::PositionAttitudeTransform;
        osg::ref_ptr<osg::MatrixTransform> mHand = new osg::MatrixTransform;
        osg::ref_ptr<osg::MatrixTransform> mCorrection = new osg::MatrixTransform;
        osg::ref_ptr<osg::MatrixTransform> mWeapon = new osg::MatrixTransform;

        AttachmentTest()
        {
            mActor->addChild(mHand);
            mHand->addChild(mCorrection);
            mCorrection->addChild(mWeapon);
            mCorrection->setUpdateCallback(new SceneUtil::AttachWithoutScale(mActor));
            mHand->setMatrix(osg::Matrix::rotate(0.7, osg::Vec3(1, 0, 0))
                * osg::Matrix::translate(10, 20, 30));
            mWeapon->setMatrix(osg::Matrix::scale(1.5, 1.5, 1.5));
        }

        void checkScale(const osg::Vec3f& scale)
        {
            mActor->setScale(scale);
            osgUtil::UpdateVisitor update;
            mActor->accept(update);
            const osg::Matrix world = osg::computeLocalToWorld({ mActor, mHand, mCorrection, mWeapon });
            const osg::Matrix expected = mWeapon->getMatrix() * mHand->getMatrix();
            for (unsigned row = 0; row < 3; ++row)
                for (unsigned column = 0; column < 3; ++column)
                    EXPECT_NEAR(world(row, column), expected(row, column), 1e-5);
            // The grip follows the scaled hand instead of staying at the actor's unscaled hand position.
            const osg::Vec3 expectedGrip(10 * scale.x(), 20 * scale.y(), 30 * scale.z());
            EXPECT_NEAR((world.getTrans() - expectedGrip).length(), 0, 1e-5);
        }
    };

    TEST_F(AttachmentTest, retains_weapon_size_when_actor_scale_changes)
    {
        checkScale(osg::Vec3f(0.5, 0.5, 0.5));
        checkScale(osg::Vec3f(2, 2, 2));
        checkScale(osg::Vec3f(1, 1, 1));
    }

    TEST_F(AttachmentTest, cancels_nonuniform_race_scale_for_rotated_weapons)
    {
        checkScale(osg::Vec3f(0.8, 0.8, 1.2));
        mHand->setMatrix(osg::Matrix::rotate(1.1, osg::Vec3(0, 0, 1))
            * osg::Matrix::translate(10, 20, 30));
        checkScale(osg::Vec3f(1.2, 1.2, 0.9));
    }
}
