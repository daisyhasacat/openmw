#include <gtest/gtest.h>

#include <components/lua/luastate.hpp>
#include <components/lua/utilpackage.hpp>
#include <components/sceneutil/portalmath.hpp>

namespace
{
    TEST(PortalPlacement, GroundedBodyFitsRegardlessOfCameraHeightAndPitch)
    {
        LuaUtil::LuaState state{ nullptr, nullptr };
        state.addInternalLibSearchPath(std::filesystem::path{ OPENMW_PROJECT_SOURCE_DIR } / "components/lua");
        sol::state_view lua = state.unsafeState();
        lua["util"] = LuaUtil::initUtilPackage(lua);
        lua.safe_script(R"(
            definitions = {}
            cameraX, cameraHeight, cameraPitch, floorHeight = 0, 128, 0, 0
            groundHit = true
            local packages = {
                ['openmw.util'] = util,
                ['openmw.camera'] = {
                    getYaw = function() return 0 end,
                    getExtraYaw = function() return 0 end,
                    getPitch = function() return cameraPitch end,
                    getExtraPitch = function() return 0 end,
                    getPosition = function() return util.vector3(cameraX, 0, cameraHeight) end,
                    removePortal = function(id) definitions[id] = nil end,
                    setPortal = function(id, data) definitions[id] = data end,
                },
                ['openmw.self'] = { position = util.vector3(0, 0, 0), cell = {}, object = {} },
                ['openmw.core'] = { sendGlobalEvent = function() end },
                ['openmw.ui'] = { showMessage = function() end },
                ['openmw.input'] = { KEY = { F8 = 8, F9 = 9 } },
                ['openmw.nearby'] = {
                    COLLISION_TYPE = { World = 1, HeightMap = 2 },
                    castRay = function(from, to, options)
                        assert(options.collisionType == 3)
                        assert(from.z > to.z)
                        return { hit = groundHit,
                            hitPos = util.vector3(from.x, from.y, floorHeight),
                            hitNormal = util.vector3(0, 0, 1) }
                    end,
                },
            }
            require = function(name) return assert(packages[name], name) end
        )");
        const auto script = std::filesystem::path{ OPENMW_PROJECT_SOURCE_DIR }
            / "files/lua_examples/world_portals/scripts/world_portals/player.lua";
        lua["portalScript"] = lua.safe_script_file(script.string()).get<sol::table>();
        // Exercise the actual hotkey handler with first/third-person camera
        // heights, pitched views, a raised destination floor, and no floor hit.
        for (const auto& setup : { "cameraHeight = 128; cameraPitch = 0; floorHeight = 0",
                 "cameraHeight = 220; cameraPitch = 0.7; floorHeight = 12",
                 "cameraHeight = 50; cameraPitch = -0.7; floorHeight = -16",
                 "groundHit = false; floorHeight = 0" })
        {
            lua.safe_script(setup);
            lua.safe_script("cameraX = 0; portalScript.engineHandlers.onKeyPress({code = 8}); "
                            "cameraX = 400; portalScript.engineHandlers.onKeyPress({code = 9})");
            const sol::table definitions = lua["definitions"];
            const sol::table portal = definitions["example.world_portals.default.1"];
            const osg::Vec3f center = portal["position"];
            const osg::Vec3f destination = portal["destination"];
            const osg::Vec2f size = portal["size"];
            const float floor = lua["floorHeight"];
            EXPECT_FLOAT_EQ(center.z() - size.y() / 2, floor);
            EXPECT_FLOAT_EQ(destination.z() - size.y() / 2, floor);
            const osg::Vec3f bodyCenter(0, 0, floor + 65);
            const osg::Vec3f halfExtents(16, 16, 64);
            EXPECT_TRUE(SceneUtil::portalSweepFits(
                bodyCenter - center + osg::Vec3f(0, 220, 0),
                bodyCenter - center + osg::Vec3f(0, 140, 0), halfExtents, size));
        }
    }
}
