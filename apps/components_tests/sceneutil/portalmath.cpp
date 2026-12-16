#include <components/sceneutil/portalmath.hpp>
#include <components/sceneutil/portalobjectview.hpp>
#include <gtest/gtest.h>
#include <limits>
#include <osg/BoundingBox>
#include <osg/Group>

namespace
{
    TEST(PortalMath, ExitMapsToEntranceWithHalfTurn)
    {
        auto entrance = SceneUtil::portalFrame(osg::Vec3f(20, -50, 10), 0.7f);
        auto exit = SceneUtil::portalFrame(osg::Vec3f(-120, 75, 90), -1.2f);
        auto view = SceneUtil::portalViewTransform(entrance, exit);
        osg::Vec3d local(12, 40, 25);
        osg::Vec3d expected = osg::Vec3d(-12, -40, 25) * entrance;
        EXPECT_NEAR(((local * exit) * view - expected).length(), 0, 1e-5);
        auto reverse = SceneUtil::portalViewTransform(exit, entrance);
        // OSG can be configured with single-precision matrices.
        EXPECT_NEAR(((local * view) * reverse - local).length(), 0, 1e-4);
    }

    TEST(PortalMath, ExitPlaneRejectsVirtualEyeSide)
    {
        auto exit = SceneUtil::portalFrame(osg::Vec3f(80, 30, 70), 1.3f);
        auto plane = SceneUtil::portalExitPlane(exit);
        EXPECT_NEAR(plane.distance(osg::Vec3d(15, 0, 20) * exit), 0, 1e-5);
        EXPECT_GT(plane.distance(osg::Vec3d(0, 10, 0) * exit), 0);
        EXPECT_LT(plane.distance(osg::Vec3d(0, -10, 0) * exit), 0);
    }

    TEST(PortalMath, ProjectionMatchesEntranceForAnOffCenterEye)
    {
        auto entrance = SceneUtil::portalFrame(osg::Vec3f(0, 0, 0), 0);
        auto exit = SceneUtil::portalFrame(osg::Vec3f(600, -200, 50), 1.1f);
        auto view = SceneUtil::portalViewTransform(entrance, exit);
        auto eye = osg::Matrix::lookAt(osg::Vec3d(25, 180, 40), osg::Vec3d(0, 0, 0), osg::Vec3d(0, 0, 1));
        auto projection = osg::Matrix::perspective(65, 1.6, 1, 5000);
        osg::Vec3d corner(64, 0, 120);
        auto entranceScreen = corner * entrance * eye * projection;
        auto exitScreen = osg::Vec3d(-64, 0, 120) * exit * view * eye * projection;
        EXPECT_NEAR((entranceScreen - exitScreen).length(), 0, 1e-5);
    }

    TEST(PortalMath, BodyHalvesKeepComplementarySidesInCameraSpace)
    {
        const auto entrance = SceneUtil::portalFrame({ 100, 70, 40 }, 0.4f);
        const auto exit = SceneUtil::portalFrame({ -500, 240, 80 }, -1.1f);
        const auto warp = SceneUtil::portalViewTransform(exit, entrance);
        const auto view = osg::Matrix::lookAt(osg::Vec3d(100, 300, 150), osg::Vec3d(100, 70, 40), osg::Vec3d(0, 0, 1));
        auto sourcePlane = SceneUtil::portalExitPlane(entrance);
        osg::Plane copyPlane(-sourcePlane.asVec4());
        sourcePlane.transform(view);
        copyPlane.transform(warp * view);
        const osg::Vec3d nearHalf = osg::Vec3d(0, 8, 0) * entrance;
        const osg::Vec3d farHalf = osg::Vec3d(0, -8, 0) * entrance;
        EXPECT_GT(sourcePlane.distance(nearHalf * view), 0);
        EXPECT_LT(sourcePlane.distance(farHalf * view), 0);
        EXPECT_LT(copyPlane.distance(nearHalf * warp * view), 0);
        EXPECT_GT(copyPlane.distance(farHalf * warp * view), 0);
    }

    TEST(PortalMath, CrossingPreservesThirdPersonOrbitDirection)
    {
        const float entranceYaw = 0.4f, exitYaw = -1.1f;
        const float cameraYaw = 0.9f, cameraPitch = 0.3f;
        const auto entrance = SceneUtil::portalFrame({ 100, 70, 40 }, entranceYaw);
        const auto exit = SceneUtil::portalFrame({ -500, 240, 80 }, exitYaw);
        const auto warp = SceneUtil::portalViewTransform(exit, entrance);
        const float crossingYaw = exitYaw + osg::PIf - entranceYaw;
        const osg::Quat before
            = osg::Quat(cameraPitch, osg::Vec3d(1, 0, 0)) * osg::Quat(cameraYaw, osg::Vec3d(0, 0, 1));
        const osg::Quat after
            = osg::Quat(cameraPitch, osg::Vec3d(1, 0, 0)) * osg::Quat(cameraYaw - crossingYaw, osg::Vec3d(0, 0, 1));
        const auto offset = before * osg::Vec3d(0, -192, 0);
        EXPECT_NEAR((osg::Matrix::transform3x3(offset, warp) - after * osg::Vec3d(0, -192, 0)).length(), 0, 1e-4);
    }
    TEST(PortalMath, CrossingIsOneSidedAndInsideOpening)
    {
        const auto entrance = SceneUtil::portalFrame(osg::Vec3f(), 0);
        const osg::Vec2f size(128, 240);
        auto hit = SceneUtil::portalCrossing(osg::Vec3f(0, 10, 0), osg::Vec3f(0, -30, 0), entrance, size);
        ASSERT_TRUE(hit);
        EXPECT_FLOAT_EQ(*hit, 0.25f);
        EXPECT_FALSE(SceneUtil::portalCrossing(osg::Vec3f(0, -10, 0), osg::Vec3f(0, 10, 0), entrance, size));
        EXPECT_FALSE(SceneUtil::portalCrossing(osg::Vec3f(0, 10, 0), osg::Vec3f(0, 5, 0), entrance, size));
        EXPECT_FALSE(SceneUtil::portalCrossing(osg::Vec3f(65, 10, 0), osg::Vec3f(65, -10, 0), entrance, size));
        EXPECT_FALSE(SceneUtil::portalCrossing(osg::Vec3f(0, 10, 121), osg::Vec3f(0, -10, 121), entrance, size));
        EXPECT_FALSE(SceneUtil::portalCrossing(osg::Vec3f(0, 0, 0), osg::Vec3f(0, 0, 0), entrance, size));
    }

    TEST(PortalMath, FastCrossingUsesIntersectionInsteadOfEndPoint)
    {
        const auto entrance = SceneUtil::portalFrame(osg::Vec3f(100, -400, 75), 0.8f);
        const osg::Vec3f from = osg::Vec3f(-100, 100, 0) * entrance;
        const osg::Vec3f to = osg::Vec3f(100, -100, 0) * entrance;
        auto hit = SceneUtil::portalCrossing(from, to, entrance, osg::Vec2f(128, 240));
        ASSERT_TRUE(hit);
        EXPECT_NEAR(*hit, 0.5f, 1e-5);
    }

    TEST(PortalMath, CrossingTransformPreservesExitSideAndMomentumLength)
    {
        const auto entrance = SceneUtil::portalFrame(osg::Vec3f(10, 20, 100), 0.3f);
        const auto exit = SceneUtil::portalFrame(osg::Vec3f(-800, 450, 2000), -1.4f);
        const auto warp = SceneUtil::portalViewTransform(exit, entrance);
        const osg::Vec3f after = osg::Vec3f(15, -12, -50) * entrance * warp * osg::Matrix::inverse(exit);
        EXPECT_NEAR(after.x(), -15, 1e-4);
        EXPECT_NEAR(after.y(), 12, 1e-4);
        EXPECT_NEAR(after.z(), -50, 1e-4);
        const osg::Vec3f velocity(70, -90, -130);
        const auto rotated = osg::Matrix::transform3x3(velocity, warp);
        EXPECT_NEAR(rotated.length(), velocity.length(), 1e-4);
        EXPECT_NEAR(rotated.z(), velocity.z(), 1e-4);
    }

    TEST(PortalMath, MeshApertureRejectsBoundingRectangleCorners)
    {
        // A diamond is a minimal nonrectangular mesh aperture.
        const std::vector<osg::Vec2f> triangles{ { -2, 0 }, { 0, 3 }, { 2, 0 }, { -2, 0 }, { 2, 0 }, { 0, -3 } };
        const auto entrance = SceneUtil::portalFrame(osg::Vec3f(15, 20, 30), 0.7f);
        auto cross = [&](float x, float z) {
            return SceneUtil::portalCrossing(osg::Vec3f(x, 10, z) * entrance, osg::Vec3f(x, -10, z) * entrance,
                entrance, osg::Vec2f(4, 6), triangles);
        };
        EXPECT_TRUE(cross(0, 0));
        EXPECT_TRUE(cross(0.5f, 1));
        EXPECT_FALSE(cross(1.5f, 2));
        EXPECT_FALSE(cross(-1.5f, -2));
    }

    TEST(PortalMath, MeshAperturePreservesGapsAndIgnoresWinding)
    {
        const std::vector<osg::Vec2f> triangles{ { -3, -1 }, { -3, 1 }, { -1, 0 }, { 3, -1 }, { 3, 1 }, { 1, 0 } };
        EXPECT_TRUE(SceneUtil::portalContains(osg::Vec2f(-2, 0), triangles));
        EXPECT_TRUE(SceneUtil::portalContains(osg::Vec2f(2, 0), triangles));
        EXPECT_FALSE(SceneUtil::portalContains(osg::Vec2f(0, 0), triangles));
        EXPECT_FALSE(SceneUtil::portalContains(osg::Vec2f(0, 0), { { -1, 0 }, { 0, 0 }, { 1, 0 } }));
    }

    TEST(PortalMath, ApertureContainmentUsesMeshOutlineWhenPresent)
    {
        // A right triangle with its corner at bottom left: the bounding
        // rectangle's top right would accept points the outline does not.
        const std::vector<osg::Vec2f> triangles{ { -2, -3 }, { 2, -3 }, { -2, 3 } };
        const osg::Vec2f size(4, 6);
        EXPECT_TRUE(SceneUtil::portalApertureContains({ -1, 5, -1 }, size, triangles));
        EXPECT_FALSE(SceneUtil::portalApertureContains({ 1.5f, 0, 2 }, size, triangles));
        EXPECT_TRUE(SceneUtil::portalApertureContains({ 1.5f, 0, 2 }, size, {}));
        EXPECT_FALSE(SceneUtil::portalApertureContains({ 2.5f, 0, 0 }, size, {}));
    }

    TEST(PortalMath, ExitLocalMirrorsAcrossTheReciprocalHalfTurn)
    {
        // An off-centre point near one jamb of an asymmetric opening lands near
        // the opposite jamb of the paired opening.
        const std::vector<osg::Vec2f> triangles{ { -2, -3 }, { 2, -3 }, { -2, 3 } };
        const osg::Vec3f local(-1, 4, -1);
        EXPECT_EQ(SceneUtil::portalExitLocal(local), osg::Vec3f(1, -4, -1));
        EXPECT_TRUE(SceneUtil::portalApertureContains(local, { 4, 6 }, triangles));
        EXPECT_TRUE(SceneUtil::portalApertureContains(SceneUtil::portalExitLocal({ 1.5f, 0, 2 }), { 4, 6 }, triangles));
    }

    TEST(PortalMath, WholeBodyMustFitAperture)
    {
        const osg::Vec3f half(2, 3, 4);
        const osg::Vec2f size(10, 12);
        EXPECT_TRUE(SceneUtil::portalFits({ 3, 0, 2 }, half, size));
        EXPECT_FALSE(SceneUtil::portalFits({ 3.1f, 0, 0 }, half, size));
        EXPECT_FALSE(SceneUtil::portalFits({ 0, 0, 2.1f }, half, size));
        EXPECT_FALSE(SceneUtil::portalFits({}, half, { 3, 12 }));
    }

    TEST(PortalMath, CylinderFitsAtAnyPortalYaw)
    {
        const osg::Vec3f body(16, 16, 64);
        const osg::Vec2f opening(36, 132);
        for (const float yaw : { 0.f, osg::PI_4f, osg::PI_2f, osg::PIf })
        {
            const auto half = SceneUtil::portalBodyHalfExtents(body, yaw, true);
            EXPECT_FLOAT_EQ(half.x(), 16);
            EXPECT_FLOAT_EQ(half.y(), 16);
            EXPECT_TRUE(SceneUtil::portalSweepFits({ 0, 30, 0 }, { 0, -30, 0 }, half, opening));
        }
        // A box really does require additional space when turned diagonally.
        EXPECT_FALSE(SceneUtil::portalFits({}, SceneUtil::portalBodyHalfExtents(body, osg::PI_4f, false), opening));
    }

    TEST(PortalMath, AnimatedBoundsDoNotChangePortalOwnership)
    {
        // A leaning body can have its visual center across the plane before
        // its collision body crosses. Both clipped halves must remain visible.
        EXPECT_TRUE(SceneUtil::portalBodyStraddles(4, -3, 12));
        EXPECT_TRUE(SceneUtil::portalBodyStraddles(4, 3, 12));
        EXPECT_FALSE(SceneUtil::portalBodyStraddles(-4, 3, 12));
        EXPECT_FALSE(SceneUtil::portalBodyStraddles(20, 20, 12));
    }

    TEST(PortalMath, WithdrawingReducesProtrudingVolume)
    {
        const osg::Vec3f half(16, 16, 64);
        const auto initial = SceneUtil::portalClippedSweep({ 0, 4, 0 }, { 0, 4, 0 }, half);
        const auto retreat = SceneUtil::portalClippedSweep({ 0, 4, 0 }, { 0, 20, 0 }, half);
        osg::BoundingBox initialBounds, retreatBounds;
        for (const auto& point : initial)
            initialBounds.expandBy(point);
        for (const auto& point : retreat)
            retreatBounds.expandBy(point);
        EXPECT_EQ(initialBounds, retreatBounds);
        EXPECT_TRUE(SceneUtil::portalClippedSweep({ 0, 20, 0 }, { 0, 20, 0 }, half).empty());
    }

    TEST(PortalMath, FastDiagonalSweepChecksTrailingEdge)
    {
        const osg::Vec3f half(2, 3, 4);
        const osg::Vec2f size(10, 12);
        EXPECT_TRUE(SceneUtil::portalSweepFits({ 0, 20, 0 }, { 0, -20, 0 }, half, size));
        // The center fits at the plane, but the trailing edge hits the frame.
        EXPECT_FALSE(SceneUtil::portalSweepFits({ -8, 10, 0 }, { 12, -10, 0 }, half, size));
        EXPECT_FALSE(SceneUtil::portalSweepFits({ 12, -10, 0 }, { -8, 10, 0 }, half, size));
        EXPECT_FALSE(SceneUtil::portalSweepFits({ 0, 1, 0 }, { 5, 1, 0 }, half, size));
        EXPECT_TRUE(SceneUtil::portalSweepFits({ 0, 1, 0 }, { 0, 20, 0 }, half, size));
    }

    TEST(PortalMath, ExitSweepContainsOnlyProtrudingVolume)
    {
        const osg::Vec3f half(2, 3, 4);
        EXPECT_TRUE(SceneUtil::portalClippedSweep({ 0, 10, 0 }, { 0, 4, 0 }, half).empty());
        const auto vertices = SceneUtil::portalClippedSweep({ 0, 4, 0 }, { 0, 1, 0 }, half);
        ASSERT_FALSE(vertices.empty());
        osg::BoundingBox bounds;
        for (const auto& v : vertices)
        {
            EXPECT_LE(v.y(), 0);
            bounds.expandBy(v);
        }
        EXPECT_FLOAT_EQ(bounds.yMin(), -2);
        EXPECT_FLOAT_EQ(bounds.yMax(), 0);
        EXPECT_FLOAT_EQ(bounds.xMin(), -2);
        EXPECT_FLOAT_EQ(bounds.xMax(), 2);
        EXPECT_FLOAT_EQ(bounds.zMin(), -4);
        EXPECT_FLOAT_EQ(bounds.zMax(), 4);
    }
}

namespace
{
    TEST(PortalTransform, TiltedFramesPreservePoseAndVelocity)
    {
        const auto source = SceneUtil::PortalTransform::frame(osg::Vec3d(10000, -20000, 300),
            osg::Quat(0.6, osg::Vec3d(1, 0, 0), -0.8, osg::Vec3d(0, 0, 1), 0.2, osg::Vec3d(0, 1, 0)));
        const auto destination = SceneUtil::PortalTransform::frame(
            osg::Vec3d(-700, 400, 900), osg::Quat(osg::PI / 2, osg::Vec3d(1, 0, 0)));
        const SceneUtil::PortalTransform transform(source, destination);
        const SceneUtil::PortalTransform reverse(destination, source);
        const osg::Vec3d point = osg::Vec3d(12, -3, 40) * source;
        const osg::Vec3d velocity(400, -600, 200);
        EXPECT_NEAR((reverse.point(transform.point(point)) - point).length(), 0, 1e-9);
        EXPECT_NEAR(transform.direction(velocity).length(), velocity.length(), 1e-9);
        EXPECT_NEAR((reverse.direction(transform.direction(velocity)) - velocity).length(), 0, 1e-9);
        const auto pose = osg::Matrixd::rotate(0.9, osg::Vec3d(0, 1, 0)) * osg::Matrixd::translate(point);
        const auto restored = reverse.pose(transform.pose(pose));
        for (unsigned row = 0; row < 4; ++row)
            for (unsigned column = 0; column < 4; ++column)
                EXPECT_NEAR(restored(row, column), pose(row, column), 1e-9);
    }

    TEST(PortalTransform, ViewAndMovementAreInverse)
    {
        const SceneUtil::PortalTransform transform(
            SceneUtil::PortalTransform::frame(osg::Vec3d(10, 20, 30), osg::Quat(0.4, osg::Vec3d(1, 0, 0))),
            SceneUtil::PortalTransform::frame(osg::Vec3d(-40, 50, 60), osg::Quat(0.8, osg::Vec3d(0, 1, 0))));
        const auto identity = transform.movement() * transform.view();
        for (unsigned row = 0; row < 4; ++row)
            for (unsigned column = 0; column < 4; ++column)
                EXPECT_NEAR(identity(row, column), row == column ? 1 : 0, 1e-12);
    }

    TEST(PortalTransform, RejectsInvalidOrientation)
    {
        EXPECT_THROW(SceneUtil::PortalTransform::frame({}, osg::Quat(0, 0, 0, 0)), std::invalid_argument);
        EXPECT_THROW(
            SceneUtil::PortalTransform::frame(osg::Vec3d(std::numeric_limits<double>::infinity(), 0, 0), osg::Quat()),
            std::invalid_argument);
    }

    TEST(PortalMath, ExactPlaneStopAndImmediateReverseNeedNoCooldown)
    {
        const auto source = SceneUtil::portalFrame(osg::Vec3f(0, 0, 0), 0);
        const auto destination = SceneUtil::portalFrame(osg::Vec3f(100, 0, 0), 0);
        const osg::Vec2f size(100, 200);
        EXPECT_FALSE(SceneUtil::portalCrossing({ 0, 2, 0 }, { 0, 0, 0 }, source, size));
        EXPECT_FALSE(SceneUtil::portalCrossing({ 0, 0, 0 }, { 0, 0, 0 }, source, size));
        ASSERT_TRUE(SceneUtil::portalCrossing({ 0, 0, 0 }, { 0, -0.01f, 0 }, source, size));
        const SceneUtil::PortalTransform transform(source, destination);
        const osg::Vec3f atExit = transform.point(osg::Vec3d(0, -0.01, 0));
        const osg::Vec3f backThrough = osg::Vec3f(0, -0.01f, 0) * destination;
        EXPECT_TRUE(SceneUtil::portalCrossing(atExit, backThrough, destination, size));
        // Mapped position is exactly the rigid transformation, with no extra exit-normal displacement.
        EXPECT_NEAR((atExit - osg::Vec3f(100, 0.01f, 0)).length(), 0, 1e-5);
    }

    TEST(PortalMath, ManyRapidRoundTripsDoNotDrift)
    {
        const auto source = SceneUtil::PortalTransform::frame(osg::Vec3d(12, 30, 7), osg::Quat());
        const auto destination
            = SceneUtil::PortalTransform::frame(osg::Vec3d(3000, 40, -700), osg::Quat(0.7, osg::Vec3d(0, 0, 1)));
        const SceneUtil::PortalTransform forward(source, destination), reverse(destination, source);
        const osg::Vec3d original(18, -0.1, 13);
        auto point = original;
        for (unsigned i = 0; i < 1000; ++i)
            point = reverse.point(forward.point(point));
        EXPECT_NEAR((point - original).length(), 0, 1e-8);
    }
}

namespace
{
    TEST(PortalMath, EyeCanCrossBeforeBodyAndReverseWithoutDelay)
    {
        const auto entrance = SceneUtil::portalFrame({ 0, 0, 90 }, 0);
        const auto exit = SceneUtil::portalFrame({ 1000, 400, 200 }, 0.8f);
        const osg::Vec2f size(128, 180);
        const osg::Vec3f owner(0, 2, 1);
        const osg::Vec3f eye(0, -3, 130);
        const auto mapped = SceneUtil::portalCameraTransform(owner, eye, entrance, exit, size);
        ASSERT_TRUE(mapped);
        EXPECT_FALSE(SceneUtil::portalCameraTransform(owner, { 0, 1, 130 }, entrance, exit, size));
        EXPECT_FALSE(SceneUtil::portalCameraTransform(owner, { 0, 0, 130 }, entrance, exit, size));
        // Merely backing the eye out switches back immediately; no timer or body transfer.
        EXPECT_FALSE(SceneUtil::portalCameraTransform(owner, { 0, 3, 130 }, entrance, exit, size));
        const osg::Vec3d expected = SceneUtil::PortalTransform(entrance, exit).point(osg::Vec3d(eye));
        EXPECT_NEAR((osg::Vec3d(eye) * *mapped - expected).length(), 0, 1e-9);
    }

    TEST(PortalMath, EyeCanRemainBehindAfterBodyCrosses)
    {
        const auto entrance = SceneUtil::portalFrame({ 0, 0, 90 }, 0);
        const auto exit = SceneUtil::portalFrame({ 1000, 400, 200 }, 0.8f);
        const osg::Vec2f size(128, 180);
        const SceneUtil::PortalTransform movement(entrance, exit);
        const osg::Vec3d owner = movement.point({ 0, -2, 1 });
        const osg::Vec3d eye = movement.point({ 0, 3, 130 });
        const auto mapped = SceneUtil::portalCameraTransform(owner, eye, exit, entrance, size);
        ASSERT_TRUE(mapped);
        EXPECT_NEAR((eye * *mapped - osg::Vec3d(0, 3, 130)).length(), 0, 1e-4);
        // Once both eye and body are on the destination side, use its ordinary view.
        EXPECT_FALSE(SceneUtil::portalCameraTransform(owner, movement.point({ 0, -3, 130 }), exit, entrance, size));
    }

    TEST(PortalMath, EyeMappingRequiresIntersectionInsideOpening)
    {
        const auto entrance = SceneUtil::portalFrame({}, 0);
        const auto exit = SceneUtil::portalFrame({ 1000, 0, 0 }, 0);
        EXPECT_FALSE(SceneUtil::portalCameraTransform({ 100, 1, 0 }, { 100, -1, 0 }, entrance, exit, { 128, 180 }));
        EXPECT_FALSE(SceneUtil::portalCameraTransform({ 0, 1, 100 }, { 0, -1, 100 }, entrance, exit, { 128, 180 }));
    }

    TEST(PortalMath, EyeMappingPreservesPerspectiveAndFirstPersonEquipmentPose)
    {
        const auto entrance = SceneUtil::portalFrame({ 0, 0, 90 }, 0);
        const auto exit = SceneUtil::portalFrame({ 1000, 400, 200 }, 0.8f);
        const SceneUtil::PortalTransform movement(entrance, exit);
        const osg::Vec3d eye(0, -3, 130), forward(0.2, -1, 0.3), up(0, 0, 1);
        const auto sourceView = osg::Matrixd::lookAt(eye, eye + forward, up);
        const auto mappedEye = movement.point(eye);
        const auto destinationView
            = osg::Matrixd::lookAt(mappedEye, mappedEye + movement.direction(forward), movement.direction(up));
        const osg::Vec3d worldPoint(12, -80, 110);
        EXPECT_NEAR((movement.point(worldPoint) * destinationView - worldPoint * sourceView).length(), 0, 1e-8);
        const auto correction = osg::Matrixd::inverse(destinationView) * sourceView;
        const auto handPose = osg::Matrixd::rotate(0.2, osg::Vec3d(1, 0, 0)) * osg::Matrixd::translate(8, -15, 110);
        const auto expected = handPose * sourceView;
        const auto actual = handPose * destinationView * correction;
        for (unsigned row = 0; row < 4; ++row)
            for (unsigned column = 0; column < 4; ++column)
                EXPECT_NEAR(actual(row, column), expected(row, column), 1e-8);
    }
}

namespace
{
    class PortalVisitedNode : public osg::Node
    {
    public:
        int mUpdates = 0;
        int mCulls = 0;
        void traverse(osg::NodeVisitor& visitor) override
        {
            if (visitor.getVisitorType() == osg::NodeVisitor::UPDATE_VISITOR)
                ++mUpdates;
            if (visitor.getVisitorType() == osg::NodeVisitor::CULL_VISITOR)
                ++mCulls;
        }
    };

    TEST(PortalObjectView, BothBodyHalvesShareOneAnimationUpdate)
    {
        osg::ref_ptr<osg::Group> root = new osg::Group;
        osg::ref_ptr<PortalVisitedNode> actor = new PortalVisitedNode;
        root->addChild(actor);
        root->addChild(new SceneUtil::PortalObjectView(actor));
        root->addChild(new SceneUtil::PortalObjectView(actor));
        osg::NodeVisitor update(osg::NodeVisitor::UPDATE_VISITOR, osg::NodeVisitor::TRAVERSE_ALL_CHILDREN);
        root->accept(update);
        EXPECT_EQ(actor->mUpdates, 1);
        osg::NodeVisitor cull(osg::NodeVisitor::CULL_VISITOR, osg::NodeVisitor::TRAVERSE_ALL_CHILDREN);
        root->accept(cull);
        EXPECT_EQ(actor->mCulls, 3);
        EXPECT_EQ(actor->getNumParents(), 1u);
    }

    TEST(PortalObjectView, RetainedActorCanRenderWhileItsCellIsHidden)
    {
        osg::ref_ptr<osg::Group> cell = new osg::Group;
        cell->setNodeMask(0);
        osg::ref_ptr<PortalVisitedNode> actor = new PortalVisitedNode;
        cell->addChild(actor);
        osg::ref_ptr<SceneUtil::PortalObjectView> view = new SceneUtil::PortalObjectView(actor);
        osg::NodeVisitor cull(osg::NodeVisitor::CULL_VISITOR, osg::NodeVisitor::TRAVERSE_ALL_CHILDREN);
        cell->accept(cull);
        EXPECT_EQ(actor->mCulls, 0);
        view->accept(cull);
        EXPECT_EQ(actor->mCulls, 1);
        cell->removeChild(actor);
        actor = nullptr;
        EXPECT_NO_THROW(view->accept(cull));
    }
}

namespace
{
    TEST(PortalMath, CrossCellBodyHalvesMeetAtTheSameViewPosition)
    {
        const auto entrance = SceneUtil::portalFrame({ 102400, 110732, 884 }, osg::PIf);
        const auto exit = SceneUtil::portalFrame({ -253, 88, 91 }, 0.7f);
        const SceneUtil::PortalTransform mapping(entrance, exit);
        const auto ownerView = osg::Matrixd::lookAt(
            osg::Vec3d(102500, 110500, 990), osg::Vec3d(102400, 110732, 884), osg::Vec3d(0, 0, 1));
        const auto destinationView = mapping.view() * ownerView;
        const auto sourcePlane = SceneUtil::portalExitPlane(entrance);
        const auto destinationPlane = SceneUtil::portalExitPlane(exit);
        for (float distance : { -12.f, -1.f, 0.f, 1.f, 12.f })
        {
            const osg::Vec3d point = osg::Vec3d(8, distance, 20) * osg::Matrixd(entrance);
            const auto copy = mapping.point(point);
            EXPECT_NEAR((point * ownerView - copy * destinationView).length(), 0, 1e-8);
            EXPECT_NEAR(sourcePlane.distance(point), -destinationPlane.distance(copy), 0.02);
            // Every point belongs to one visible half; neither half moves the skeleton.
            EXPECT_TRUE(sourcePlane.distance(point) >= -0.02 || destinationPlane.distance(copy) >= -0.02);
        }
    }
}

namespace
{
    TEST(PortalMath, ThirdPersonHeightTracksEyeAcrossBodyTransfer)
    {
        // Before body transfer the trailing eye is on the entrance's positive
        // side. After transfer the reciprocal portal sees its negative distance.
        // Changing owner cell must not change camera height.
        for (const double distance : { 192.0, 96.0, 24.0, 0.01, 0.0 })
            EXPECT_DOUBLE_EQ(
                SceneUtil::portalCameraHeightBlend(distance, 192), SceneUtil::portalCameraHeightBlend(-distance, 192));
        EXPECT_DOUBLE_EQ(SceneUtil::portalCameraHeightBlend(0, 192), 0);
        EXPECT_DOUBLE_EQ(SceneUtil::portalCameraHeightBlend(192, 192), 1);
        EXPECT_DOUBLE_EQ(SceneUtil::portalCameraHeightBlend(384, 192), 1);
        EXPECT_DOUBLE_EQ(SceneUtil::portalCameraHeightBlend(96, 192), 0.5);
        // Flat tangents avoid a vertical jerk at the opening and at full height.
        EXPECT_LT(SceneUtil::portalCameraHeightBlend(0.01, 192), 1e-8);
        EXPECT_LT(1 - SceneUtil::portalCameraHeightBlend(191.99, 192), 1e-8);
    }
}

namespace
{
    TEST(PortalMath, FirstPersonCrossingTestsOpeningAtEyeHeight)
    {
        const auto entrance = SceneUtil::portalFrame({ 0, 0, 100 }, 0.6f);
        const auto exit = SceneUtil::portalFrame({ 1000, 400, 200 }, -0.3f);
        const osg::Vec3f feet = osg::Vec3f(0, 1, -100) * entrance;
        const osg::Vec3f eye = osg::Vec3f(0, -3, 30) * entrance;
        const osg::Vec2f size(128, 100);
        // The feet-to-eye diagonal intersects below the aperture.
        EXPECT_FALSE(SceneUtil::portalCameraTransform(feet, eye, entrance, exit, size));
        const auto anchor = SceneUtil::portalCameraOwnerAtEyeHeight(feet, eye);
        const auto mapped = SceneUtil::portalCameraTransform(anchor, eye, entrance, exit, size);
        ASSERT_TRUE(mapped);
        EXPECT_NEAR(
            (osg::Vec3d(eye) * *mapped - SceneUtil::PortalTransform(entrance, exit).point(osg::Vec3d(eye))).length(), 0,
            1e-8);
        // Reversing before the body transfers restores the entrance view immediately.
        const osg::Vec3f backedOut = osg::Vec3f(0, 1, 30) * entrance;
        EXPECT_FALSE(SceneUtil::portalCameraTransform(
            SceneUtil::portalCameraOwnerAtEyeHeight(feet, backedOut), backedOut, entrance, exit, size));
    }
}
