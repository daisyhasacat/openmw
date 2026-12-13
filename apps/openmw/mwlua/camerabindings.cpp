#include "camerabindings.hpp"
#include "context.hpp"
#include "luamanagerimp.hpp"
#include "object.hpp"
#include <components/esm/util.hpp>

#include <components/lua/luastate.hpp>
#include <components/lua/utilpackage.hpp>
#include <components/misc/convert.hpp>
#include <components/misc/finitevalues.hpp>
#include <components/settings/values.hpp>

#include "../mwbase/environment.hpp"
#include "../mwbase/world.hpp"
#include "../mwphysics/raycasting.hpp"
#include "../mwrender/camera.hpp"
#include "../mwrender/portal.hpp"
#include "../mwrender/renderingmanager.hpp"
#include "../mwworld/cellstore.hpp"
#include "../mwworld/worldmodel.hpp"

namespace MWLua
{
    using CameraMode = MWRender::Camera::Mode;

    sol::table initCameraPackage(const Context& context)
    {
        using Misc::FiniteFloat;
        sol::state_view lua = context.sol();

        MWRender::Camera* camera = MWBase::Environment::get().getWorld()->getCamera();
        MWRender::RenderingManager* renderingManager = MWBase::Environment::get().getWorld()->getRenderingManager();

        sol::table api(lua, sol::create);
        api["MODE"] = LuaUtil::makeStrictReadOnly(
            lua.create_table_with("Static", CameraMode::Static, "FirstPerson", CameraMode::FirstPerson, "ThirdPerson",
                CameraMode::ThirdPerson, "Vanity", CameraMode::Vanity, "Preview", CameraMode::Preview));

        api["getMode"] = [camera]() -> int { return static_cast<int>(camera->getMode()); };
        api["getQueuedMode"] = [camera]() -> sol::optional<int> {
            std::optional<CameraMode> mode = camera->getQueuedMode();
            if (mode)
                return static_cast<int>(*mode);
            else
                return sol::nullopt;
        };
        api["setMode"] = [camera](int mode, sol::optional<bool> force) {
            camera->setMode(static_cast<CameraMode>(mode), force ? *force : false);
        };

        api["allowCharacterDeferredRotation"] = [camera](bool v) { camera->allowCharacterDeferredRotation(v); };
        api["showCrosshair"] = [camera](bool v) { camera->showCrosshair(v); };

        api["getTrackedPosition"]
            = [camera]() -> glm::vec3 { return Misc::Convert::toGlm(camera->getTrackedPosition()); };
        api["getPosition"] = [camera]() -> glm::vec3 { return Misc::Convert::toGlm(camera->getPosition()); };

        // All angles are negated in order to make camera rotation consistent with objects rotation.
        // TODO: Fix the inconsistency of rotation direction in camera.cpp.
        api["getPitch"] = [camera]() { return -camera->getPitch(); };
        api["getYaw"] = [camera]() { return -camera->getYaw(); };
        api["getRoll"] = [camera]() { return -camera->getRoll(); };

        api["setStaticPosition"]
            = [camera](const glm::vec3& pos) { camera->setStaticPosition(Misc::Convert::toOsg(pos)); };
        api["setPitch"] = [camera](const FiniteFloat v) {
            camera->setPitch(-v, true);
            if (camera->getMode() == CameraMode::ThirdPerson)
                camera->calculateDeferredRotation();
        };
        api["setYaw"] = [camera](const FiniteFloat v) {
            camera->setYaw(-v, true);
            if (camera->getMode() == CameraMode::ThirdPerson)
                camera->calculateDeferredRotation();
        };
        api["setRoll"] = [camera](const FiniteFloat v) { camera->setRoll(-v); };
        api["setExtraPitch"] = [camera](const FiniteFloat v) { camera->setExtraPitch(-v); };
        api["setExtraYaw"] = [camera](const FiniteFloat v) { camera->setExtraYaw(-v); };
        api["setExtraRoll"] = [camera](const FiniteFloat v) { camera->setExtraRoll(-v); };
        api["setProjectionOffset"] = [renderingManager](const glm::vec2& v) {
            renderingManager->setProjectionOffset(Misc::Convert::toOsg(v));
        };
        api["getExtraPitch"] = [camera]() { return -camera->getExtraPitch(); };
        api["getExtraYaw"] = [camera]() { return -camera->getExtraYaw(); };
        api["getExtraRoll"] = [camera]() { return -camera->getExtraRoll(); };
        api["getProjectionOffset"] = [renderingManager]() -> glm::vec2 {
            return Misc::Convert::toGlm(renderingManager->getProjectionOffset());
        };

        api["getThirdPersonDistance"] = [camera]() { return camera->getCameraDistance(); };
        api["setPreferredThirdPersonDistance"]
            = [camera](const FiniteFloat v) { camera->setPreferredCameraDistance(v); };

        api["getFirstPersonOffset"]
            = [camera]() -> glm::vec3 { return Misc::Convert::toGlm(camera->getFirstPersonOffset()); };
        api["setFirstPersonOffset"]
            = [camera](const glm::vec3& v) { camera->setFirstPersonOffset(Misc::Convert::toOsg(v)); };

        api["getFocalPreferredOffset"]
            = [camera]() -> glm::vec2 { return Misc::Convert::toGlm(camera->getFocalPointTargetOffset()); };
        api["setFocalPreferredOffset"]
            = [camera](const glm::vec2& v) { camera->setFocalPointTargetOffset(Misc::Convert::toOsg(v)); };
        api["getFocalTransitionSpeed"] = [camera]() { return camera->getFocalPointTransitionSpeed(); };
        api["setFocalTransitionSpeed"] = [camera](const FiniteFloat v) { camera->setFocalPointTransitionSpeed(v); };
        api["instantTransition"] = [camera]() { camera->instantTransition(); };

        api["getCollisionType"] = [camera]() { return camera->getCollisionType(); };
        api["setCollisionType"] = [camera](int collisionType) { camera->setCollisionType(collisionType); };

        api["getBaseFieldOfView"] = [] { return osg::DegreesToRadians(Settings::camera().mFieldOfView); };
        api["getFieldOfView"]
            = [renderingManager]() { return osg::DegreesToRadians(renderingManager->getFieldOfView()); };
        api["setFieldOfView"]
            = [renderingManager](const FiniteFloat v) { renderingManager->setFieldOfView(osg::RadiansToDegrees(v)); };

        api["getBaseViewDistance"] = [] { return Settings::camera().mViewingDistance.get(); };
        api["getViewDistance"] = [renderingManager]() { return renderingManager->getViewDistance(); };
        api["setViewDistance"]
            = [renderingManager](const FiniteFloat d) { renderingManager->setViewDistance(d, true); };

        api["getViewTransform"]
            = [camera]() { return LuaUtil::TransformM{ Misc::Convert::toGlm(camera->getViewMatrix()) }; };

        // Both viewport<->world helpers keep their math in osg (row-vector) and only convert
        // at the sol boundary; less risk of botching the projection algebra during the flip.
        api["viewportToWorldVector"] = [camera, renderingManager](glm::vec2 pos) -> glm::vec3 {
            const double width = Settings::video().mResolutionX;
            const double height = Settings::video().mResolutionY;
            double aspect = (height == 0.0) ? 1.0 : width / height;
            double fovTan = std::tan(osg::DegreesToRadians(renderingManager->getFieldOfView()) / 2);
            osg::Matrixf invertedViewMatrix;
            invertedViewMatrix.invert(camera->getViewMatrix());
            float x = static_cast<float>((pos.x * 2 - 1) * aspect * fovTan);
            float y = static_cast<float>((1 - pos.y * 2) * fovTan);
            return Misc::Convert::toGlm(invertedViewMatrix.preMult(osg::Vec3f(x, y, -1)) - camera->getPosition());
        };

        api["worldToViewportVector"] = [camera](glm::vec3 posIn) {
            const int width = Settings::video().mResolutionX;
            const int height = Settings::video().mResolutionY;

            const osg::Vec3f pos = Misc::Convert::toOsg(posIn);
            osg::Matrix windowMatrix
                = osg::Matrix::translate(1.0, 1.0, 1.0) * osg::Matrix::scale(0.5 * width, 0.5 * height, 0.5);
            osg::Vec3f vpCoords = pos * (camera->getViewMatrix() * camera->getProjectionMatrix() * windowMatrix);

            // Move 0,0 to top left to match viewportToWorldVector
            vpCoords.y() = height - vpCoords.y();

            // Set the z component to be distance from camera, in world space units
            vpCoords.z() = (pos - camera->getPosition()).length();

            return Misc::Convert::toGlm(vpCoords);
        };

        api["getFocusRay"] = []() { return MWBase::Environment::get().getWorld()->getFocusRay(); };

        api["setPortal"] = [context, renderingManager](std::string id, sol::table options) {
            MWRender::PortalDefinition definition;
            const sol::optional<LObject> surface = options["surfaceObject"];
            const sol::optional<LObject> destinationSurface = options["destinationSurfaceObject"];
            definition.mPosition
                = surface ? osg::Vec3f() : Misc::Convert::toOsg(options["position"].get<LuaUtil::Vec3>());
            definition.mDestination
                = destinationSurface ? osg::Vec3f() : Misc::Convert::toOsg(options["destination"].get<LuaUtil::Vec3>());
            definition.mYaw = options["yaw"].get_or(0.f);
            definition.mDestinationYaw = options["destinationYaw"].get_or(0.f);
            definition.mSize = surface ? osg::Vec2f(1, 1) : Misc::Convert::toOsg(options["size"].get<LuaUtil::Vec2>());
            definition.mWalkThrough = options["walkThrough"].get_or(false);
            definition.mContinuous = options["continuous"].get_or(false);
            if (definition.mContinuous)
                definition.mWalkThrough = true;
            definition.validate();
            if (id.empty())
                throw std::invalid_argument("Portal id must not be empty");
            auto* playerCell = MWBase::Environment::get().getWorld()->getPlayerPtr().getCell();
            const sol::optional<LCell> source = options["cell"];
            const sol::optional<LCell> destination = options["destinationCell"];
            auto* cell = source ? source->mStore : playerCell;
            auto* destinationCell = destination ? destination->mStore : cell;
            context.mLuaManager->addAction(
                [renderingManager, id = std::move(id), definition, cell, destinationCell, surface, destinationSurface,
                    defaultDestinationCell = !destination]() mutable {
                    auto& portals = renderingManager->getPortals();
                    if (surface)
                    {
                        portals.bindSurface(definition, surface->ptr(), definition.mYaw);
                        cell = surface->ptr().getCell();
                        if (defaultDestinationCell)
                            destinationCell = cell;
                    }
                    if (destinationSurface)
                    {
                        MWRender::PortalDefinition exit;
                        portals.bindSurface(exit, destinationSurface->ptr(), definition.mDestinationYaw);
                        definition.mDestination = exit.mPosition;
                        definition.mDestinationYaw = exit.mYaw;
                        destinationCell = destinationSurface->ptr().getCell();
                    }
                    auto resolve = [](MWWorld::CellStore* store, const osg::Vec3f& position) {
                        if (store && store->isExterior())
                            return &MWBase::Environment::get().getWorldModel()->getExterior(
                                ESM::positionToExteriorCellLocation(
                                    position.x(), position.y(), store->getCell()->getWorldSpace()));
                        return store;
                    };
                    renderingManager->getPortals().set(id, definition, resolve(cell, definition.mPosition),
                        resolve(destinationCell, definition.mDestination));
                },
                "Set world portal");
        };
        api["removePortal"] = [context, renderingManager](std::string id) {
            context.mLuaManager->addAction(
                [renderingManager, id = std::move(id)] { renderingManager->getPortals().remove(id); },
                "Remove world portal");
        };

        return LuaUtil::makeReadOnly(api);
    }

}
