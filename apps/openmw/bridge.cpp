#include "bridge.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <limits>

#include <osg/Vec3f>

#include <components/debug/debuglog.hpp>
#include <components/settings/values.hpp>

#include "mwbase/environment.hpp"
#include "mwbase/luamanager.hpp"
#include "mwbase/mechanicsmanager.hpp"
#include "mwbase/soundmanager.hpp"
#include "mwbase/statemanager.hpp"
#include "mwbase/world.hpp"
#include "mwphysics/raycasting.hpp"
#include "mwrender/camera.hpp"
#include "mwrender/renderingmanager.hpp"
#include "mwmechanics/creaturestats.hpp"
#include "mwmechanics/npcstats.hpp"
#include "mwworld/esmstore.hpp"
#include <components/esm3/loadgmst.hpp>
#include "mwmechanics/damagesourcetype.hpp"
#include <components/esm3/loadweap.hpp>
#include "mwworld/cell.hpp"
#include "mwworld/class.hpp"
#include "mwworld/cellstore.hpp"
#include "mwworld/ptr.hpp"

#include <components/sceneutil/positionattitudetransform.hpp>

#include <SDL_events.h>
#include <SDL_gamecontroller.h>

#include "mwbase/windowmanager.hpp"

#ifndef _WIN32
#include <cerrno>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#endif

namespace OMW
{
    namespace
    {
        // Messages are a little-endian header { u32 type; u32 size; } followed by size bytes.
        constexpr std::uint32_t protocolVersion = 1;
        constexpr std::uint32_t msgHello = 1; // { u32 version }
        constexpr std::uint32_t msgRequest = 2; // { u64 id; f32 min[3]; f32 max[3] }
        constexpr std::uint32_t msgPose = 3; // { f32 position[3]; f32 yaw; u32 teleports (from STATE) }
        constexpr std::uint32_t msgRelease = 4; // {}
        constexpr std::uint32_t msgDied = 6; // {}: the character died (and came back)
        constexpr std::uint32_t msgHit = 5; // { f32 centre[3]; f32 radius; f32 damage }: the character's attack
        constexpr std::uint32_t msgState = 0x81; // { u32 generation; u32 worldspace; f32 position[3]; f32 yaw;
                                                 //   f32 water (the player's cell's water height; NaN: none);
                                                 //   u32 flags (bit 0: the cell is outdoors);
                                                 //   u32 teleports (moves of the player by anything but POSE) }
        constexpr std::uint32_t msgRegion = 0x82; // { u64 id; u32 generation; u32 ntris; f32 xyz[9 * ntris] }
        constexpr std::uint32_t msgKey = 0x83; // { u32 scancode (USB HID usage); u32 down }
        constexpr std::uint32_t msgMouse = 0x84; // { u32 kind; i32 a; i32 b }: 0 move (dx, dy), 1 button (1 left,
                                                 // 2 right, 3 middle; down), 2 wheel (120 per notch)
        constexpr std::uint32_t msgPad = 0x85; // XInput's gamepad: { u8 connected, lt, rt, 0; u16 buttons, 0;
                                               // i16 lx, ly, rx, ry } (y up)
        constexpr std::uint32_t msgHurt = 0x86; // { f32 health }: health the player lost while following
        constexpr std::uint32_t msgView = 0x87; // { u32 width; u32 height }: the size OpenMW renders at, in pixels

        std::uint16_t xinputButton(int button)
        {
            switch (button)
            {
                case SDL_CONTROLLER_BUTTON_A:
                    return 0x1000;
                case SDL_CONTROLLER_BUTTON_B:
                    return 0x2000;
                case SDL_CONTROLLER_BUTTON_X:
                    return 0x4000;
                case SDL_CONTROLLER_BUTTON_Y:
                    return 0x8000;
                case SDL_CONTROLLER_BUTTON_BACK:
                    return 0x20;
                case SDL_CONTROLLER_BUTTON_GUIDE:
                    return 0x400;
                case SDL_CONTROLLER_BUTTON_START:
                    return 0x10;
                case SDL_CONTROLLER_BUTTON_LEFTSTICK:
                    return 0x40;
                case SDL_CONTROLLER_BUTTON_RIGHTSTICK:
                    return 0x80;
                case SDL_CONTROLLER_BUTTON_LEFTSHOULDER:
                    return 0x100;
                case SDL_CONTROLLER_BUTTON_RIGHTSHOULDER:
                    return 0x200;
                case SDL_CONTROLLER_BUTTON_DPAD_UP:
                    return 0x1;
                case SDL_CONTROLLER_BUTTON_DPAD_DOWN:
                    return 0x2;
                case SDL_CONTROLLER_BUTTON_DPAD_LEFT:
                    return 0x4;
                case SDL_CONTROLLER_BUTTON_DPAD_RIGHT:
                    return 0x8;
                default:
                    return 0;
            }
        }

        std::int16_t flipAxis(std::int16_t value)
        {
            return static_cast<std::int16_t>(std::max(-32767, -static_cast<int>(value)));
        }

        // The client's frames, in <socket>.frames: this header, then frameSlots images from byte framesData on.
        constexpr std::uint32_t framesMagic = 0x31464B48; // "HKF1"
        constexpr std::size_t frameSlots = 3;
        constexpr std::size_t framesData = 4096;
        struct FrameSlot
        {
            std::uint32_t mSequence;
            float mPosition[3]; // the camera
            float mHeading; // z rotation: 0 faces +y, increasing clockwise
            float mPitch; // up positive
            float mRoll;
            float mFovY; // degrees
            float mSubject[3]; // the point whose depth the frame has, NaN if none
        };
        struct FramesHeader
        {
            std::uint32_t mMagic, mWidth, mHeight, mStride;
            std::uint32_t mLatest; // the newest complete slot
            std::uint32_t mSequence; // frames published so far
            std::uint32_t mReserved[2];
            FrameSlot mSlots[frameSlots];
        };
        static_assert(sizeof(FramesHeader) <= framesData);

        constexpr std::uint32_t maxMessage = 1 << 20;
        constexpr std::size_t maxPending = 256u << 20;
        constexpr int requestsPerFrame = 4;

        std::uint32_t hash32(const std::string& s)
        {
            std::uint32_t h = 2166136261u;
            for (unsigned char c : s)
                h = (h ^ c) * 16777619u;
            return h;
        }

        template <class T>
        T load(const unsigned char* p)
        {
            T v;
            std::memcpy(&v, p, sizeof v);
            return v;
        }

        bool inGame()
        {
            const auto& env = MWBase::Environment::get();
            return env.getStateManager()->getState() == MWBase::StateManager::State_Running
                && env.getWorld()->getPlayerPtr().isInCell();
        }
    }

    std::unique_ptr<Bridge> Bridge::create()
    {
        const char* path = std::getenv("OPENMW_BRIDGE_SOCKET");
        if (path == nullptr || *path == '\0')
            return nullptr;
#ifdef _WIN32
        Log(Debug::Warning) << "OPENMW_BRIDGE_SOCKET is set, but the bridge needs Unix sockets";
        return nullptr;
#else
        auto bridge = std::make_unique<Bridge>(path);
        if (bridge->mListen < 0)
            return nullptr;
        if (const char* key = std::getenv("OPENMW_BRIDGE_ACTIVATE"))
            bridge->mActivateKey = std::atoi(key);
        if (const char* script = std::getenv("OPENMW_BRIDGE_INPUT"))
        {
            std::string entries(script);
            std::size_t start = 0;
            while (start < entries.size())
            {
                std::size_t end = entries.find(';', start);
                if (end == std::string::npos)
                    end = entries.size();
                double time = 0;
                char action[8] = {};
                int scancode = 0, dy = 0;
                const std::string entry = entries.substr(start, end - start);
                if (std::sscanf(entry.c_str(), "%lf:move:%d,%d", &time, &scancode, &dy) == 3)
                    bridge->mScript.push_back({ time, false, 0, true, scancode, dy });
                else if (std::sscanf(entry.c_str(), "%lf:%7[a-z]:%d", &time, action, &scancode) == 3)
                    bridge->mScript.push_back({ time, std::strcmp(action, "down") == 0, scancode });
                start = end + 1;
            }
        }
        return bridge;
#endif
    }

#ifdef _WIN32
    Bridge::Bridge(std::string path)
        : mPath(std::move(path))
    {
    }
    Bridge::~Bridge() = default;
    void Bridge::update() {}
#else
    Bridge::Bridge(std::string path)
        : mPath(std::move(path))
    {
        sockaddr_un addr{};
        addr.sun_family = AF_UNIX;
        if (mPath.size() >= sizeof addr.sun_path)
        {
            Log(Debug::Error) << "Bridge: socket path is too long: " << mPath;
            return;
        }
        std::memcpy(addr.sun_path, mPath.c_str(), mPath.size() + 1);
        mListen = ::socket(AF_UNIX, SOCK_STREAM, 0);
        if (mListen < 0)
        {
            Log(Debug::Error) << "Bridge: socket: " << std::strerror(errno);
            return;
        }
        ::unlink(mPath.c_str());
        if (::bind(mListen, reinterpret_cast<sockaddr*>(&addr), sizeof addr) != 0 || ::listen(mListen, 1) != 0)
        {
            Log(Debug::Error) << "Bridge: cannot listen on " << mPath << ": " << std::strerror(errno);
            ::close(mListen);
            mListen = -1;
            return;
        }
        ::fcntl(mListen, F_SETFL, ::fcntl(mListen, F_GETFL) | O_NONBLOCK);
        Log(Debug::Info) << "Bridge: listening on " << mPath;
    }

    Bridge::~Bridge()
    {
        setForwardingInput(false);
        unmapFrames();
        if (mClient >= 0)
            ::close(mClient);
        if (mListen >= 0)
        {
            ::close(mListen);
            ::unlink(mPath.c_str());
        }
    }

    void Bridge::accept()
    {
        const int fd = ::accept(mListen, nullptr, nullptr);
        if (fd < 0)
            return;
        if (mClient >= 0)
        {
            Log(Debug::Warning) << "Bridge: refusing a second client";
            ::close(fd);
            return;
        }
        ::fcntl(fd, F_SETFL, ::fcntl(fd, F_GETFL) | O_NONBLOCK);
#ifdef SO_NOSIGPIPE
        const int one = 1;
        ::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
        mClient = fd;
        mSentViewWidth = mSentViewHeight = 0;
        mIn.clear();
        mOut.clear();
        mOutSent = 0;
        mRequests.clear();
        mHavePose = false;
        mCellsKey = 0; // send the state on the next update
        Log(Debug::Info) << "Bridge: client connected";
    }

    void Bridge::disconnect(const char* reason)
    {
        Log(Debug::Info) << "Bridge: client disconnected (" << reason << ")";
        ::close(mClient);
        mClient = -1;
        setForwardingInput(false);
        mRequests.clear();
        stopShowingFrames();
        unmapFrames();
        stopFollowing();
        mHavePose = false;
    }

    void Bridge::hit(const osg::Vec3f& centre, float radius, float damage)
    {
        if (!std::isfinite(radius) || !std::isfinite(damage) || radius <= 0 || radius > 1000 || damage <= 0)
            return;
        // As the player's own melee hits: through Lua's combat handling, which takes the health off, makes the
        // victim fight back and reports the assault.
        const MWWorld::Ptr player = MWBase::Environment::get().getWorld()->getPlayerPtr();
        std::vector<MWWorld::Ptr> actors;
        MWBase::Environment::get().getMechanicsManager()->getActorsInRange(centre, radius, actors);
        Log(Debug::Verbose) << "Bridge: a hit at " << centre.x() << ", " << centre.y() << ", " << centre.z()
                            << " radius " << radius << " finds " << actors.size() << " actors";
        for (const MWWorld::Ptr& actor : actors)
        {
            if (actor == player || !actor.getClass().isActor() || actor.getClass().getCreatureStats(actor).isDead())
                continue;
            Log(Debug::Info) << "Bridge: the character hits " << actor.getCellRef().getRefId() << " for " << damage;
            MWBase::Environment::get().getWindowManager()->setEnemy(actor);
            MWBase::Environment::get().getLuaManager()->onHit(player, actor, MWWorld::Ptr(), MWWorld::Ptr(),
                ESM::Weapon::AT_Chop, 1.f, 1.f, damage, true, centre, true,
                MWMechanics::DamageSourceType::Melee);
        }
    }

    void Bridge::guardHealth(const MWWorld::Ptr& player)
    {
        MWMechanics::NpcStats& stats = player.getClass().getNpcStats(player);
        MWMechanics::DynamicStat<float> health = stats.getHealth();
        if (MWBase::Environment::get().getWindowManager()->isGuiMode())
        {
            // In a menu the game can be saved (and is, on resting or travelling): the player's own health then.
            if (mHealthGuarded)
            {
                health.setCurrent(std::min(mSavedHealth, health.getModified()));
                stats.setHealth(health);
                mHealthGuarded = false;
            }
            return;
        }
        const float top = health.getModified() + 10000.f;
        if (!mHealthGuarded)
        {
            mSavedHealth = health.getCurrent();
            mHealthGuarded = true;
        }
        else if (health.getCurrent() < top - 0.01f)
        {
            // Far more than any blow: something put the health back under its maximum, not a hurt.
            const float lost = top - health.getCurrent();
            if (lost < 5000.f)
            {
                Log(Debug::Info) << "Bridge: the character loses " << lost << " health";
                send(msgHurt, &lost, sizeof lost);
            }
        }
        if (health.getCurrent() != top)
        {
            health.setCurrent(top, false, true);
            stats.setHealth(health);
        }
        // Its head is under water whenever the character swims: no drowning.
        static const float holdBreath = MWBase::Environment::get()
                                            .getESMStore()
                                            ->get<ESM::GameSetting>()
                                            .find("fHoldBreathTime")
                                            ->mValue.getFloat();
        stats.setTimeToStartDrowning(holdBreath);
    }

    void Bridge::swimSounds(const MWWorld::Ptr& player)
    {
        const MWWorld::Cell& cell = *player.getCell()->getCell();
        const osg::Vec3f position = player.getRefData().getPosition().asVec3();
        // The character swims with its feet about 35 units under the surface.
        const bool inWater = cell.hasWater() && position.z() < cell.getWaterHeight() - 20;
        MWBase::SoundManager* sounds = MWBase::Environment::get().getSoundManager();
        const double now = std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count();
        if (inWater && !mInWater)
        {
            sounds->playSound3D(player, ESM::RefId::stringRefId("DefaultLandWater"), 1.f, 1.f);
            mNextStroke = now + 0.5;
            mLastStrokePos = position;
        }
        mInWater = inWater;
        if (!inWater || now < mNextStroke)
            return;
        // A stroke each 0.7 seconds while it moves.
        const osg::Vec2f moved(position.x() - mLastStrokePos.x(), position.y() - mLastStrokePos.y());
        mLastStrokePos = position;
        mNextStroke = now + 0.7;
        if (moved.length() < 20)
            return;
        sounds->playSound3D(
            player, ESM::RefId::stringRefId(mStrokeLeft ? "Swim Left" : "Swim Right"), 1.f, 1.f);
        mStrokeLeft = !mStrokeLeft;
    }

    void Bridge::activate()
    {
        // As Morrowind's activation, but from the character rather than the camera, which is the client's, far
        // behind it: what a ray of the activation distance from its chest hits first, trying straight ahead,
        // then further to either side, up to 70 degrees.
        MWBase::World* world = MWBase::Environment::get().getWorld();
        const MWWorld::Ptr player = world->getPlayerPtr();
        if (MWBase::Environment::get().getWindowManager()->isGuiMode())
            return;
        const ESM::Position& pos = player.getRefData().getPosition();
        const osg::Vec3f from = pos.asVec3() + osg::Vec3f(0, 0, 50);
        const float reach = world->getMaxActivationDistance() + 32;
        const int mask = MWPhysics::CollisionType_World | MWPhysics::CollisionType_Door
            | MWPhysics::CollisionType_Actor;
        for (int k = 0; k <= 12; ++k)
        {
            const float turn = 0.2f * static_cast<float>((k + 1) / 2) * (k % 2 == 0 ? 1.f : -1.f);
            const float yaw = pos.rot[2] + turn;
            const osg::Vec3f to = from + osg::Vec3f(std::sin(yaw), std::cos(yaw), 0) * reach;
            const MWPhysics::RayCastingResult result
                = world->getRayCasting()->castRay(from, to, { player }, {}, mask);
            Log(Debug::Verbose) << "Bridge: activation ray at " << yaw << " from " << from.x() << ", " << from.y()
                                << ", " << from.z() << " hits "
                                << (result.mHitObject.isEmpty() ? std::string(result.mHit ? "terrain" : "nothing")
                                                                : result.mHitObject.getCellRef().getRefId().toDebugString());
            if (!result.mHit || result.mHitObject.isEmpty())
                continue;
            const MWWorld::Ptr object = result.mHitObject;
            if (!object.getClass().hasToolTip(object))
                continue;
            Log(Debug::Info) << "Bridge: the character activates " << object.getCellRef().getRefId();
            MWBase::Environment::get().getLuaManager()->objectActivated(object, player);
            return;
        }
    }

    void Bridge::stopFollowing()
    {
        if (mFollowing && inGame())
        {
            MWBase::World* world = MWBase::Environment::get().getWorld();
            const MWWorld::Ptr player = world->getPlayerPtr();
            world->setActorCollisionMode(player, true, true);
            if (mHealthGuarded)
            {
                MWMechanics::CreatureStats& stats = player.getClass().getCreatureStats(player);
                MWMechanics::DynamicStat<float> health = stats.getHealth();
                health.setCurrent(std::min(mSavedHealth, health.getModified()));
                stats.setHealth(health);
            }
        }
        mHealthGuarded = false;
        mFollowing = false;
        mHaveLastPose = false;
    }

    bool Bridge::receive()
    {
        unsigned char buf[65536];
        for (;;)
        {
            const ssize_t n = ::recv(mClient, buf, sizeof buf, 0);
            if (n > 0)
            {
                mIn.insert(mIn.end(), buf, buf + n);
                continue;
            }
            if (n == 0)
            {
                disconnect("closed");
                return false;
            }
            if (errno == EINTR)
                continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK)
                break;
            disconnect(std::strerror(errno));
            return false;
        }

        std::size_t at = 0;
        while (mIn.size() - at >= 8)
        {
            const auto type = load<std::uint32_t>(&mIn[at]);
            const auto size = load<std::uint32_t>(&mIn[at + 4]);
            if (size > maxMessage)
            {
                disconnect("oversized message");
                return false;
            }
            if (mIn.size() - at - 8 < size)
                break;
            handle(type, &mIn[at + 8], size);
            if (mClient < 0)
                return false;
            at += 8 + size;
        }
        mIn.erase(mIn.begin(), mIn.begin() + static_cast<std::ptrdiff_t>(at));
        return true;
    }

    void Bridge::handle(std::uint32_t type, const unsigned char* data, std::uint32_t size)
    {
        switch (type)
        {
            case msgHello:
                if (size >= 4 && load<std::uint32_t>(data) != protocolVersion)
                    disconnect("protocol version mismatch");
                return;
            case msgRequest:
                if (size >= 32)
                {
                    Request r;
                    r.mId = load<std::uint64_t>(data);
                    std::memcpy(r.mMin, data + 8, 12);
                    std::memcpy(r.mMax, data + 20, 12);
                    // A newer request for the same region replaces a queued one.
                    std::erase_if(mRequests, [&](const Request& q) { return q.mId == r.mId; });
                    mRequests.push_back(r);
                }
                return;
            case msgPose:
                if (size >= 16)
                {
                    if (size >= 20)
                    {
                        // A pose from before OpenMW last moved the player itself would undo that move.
                        std::uint32_t teleports;
                        std::memcpy(&teleports, data + 16, 4);
                        if (teleports != mTeleports)
                            return;
                    }
                    std::memcpy(mPose, data, 16);
                    mHavePose = std::isfinite(mPose[0]) && std::isfinite(mPose[1]) && std::isfinite(mPose[2])
                        && std::isfinite(mPose[3]);
                }
                return;
            case msgHit:
                if (size >= 20 && mFollowing && inGame())
                {
                    float values[5];
                    std::memcpy(values, data, sizeof values);
                    hit(osg::Vec3f(values[0], values[1], values[2]), values[3], values[4]);
                }
                return;
            case msgDied:
                if (mFollowing && inGame())
                {
                    // Its game brings the character back; whoever was fighting the player stops, so that it does not
                    // die again at once.
                    MWBase::MechanicsManager* mechanics = MWBase::Environment::get().getMechanicsManager();
                    const MWWorld::Ptr player = MWBase::Environment::get().getWorld()->getPlayerPtr();
                    for (const MWWorld::Ptr& actor : mechanics->getActorsFighting(player))
                        mechanics->stopCombat(actor);
                    Log(Debug::Info) << "Bridge: the character died; its enemies stop fighting";
                }
                return;
            case msgRelease:
                mHavePose = false;
                stopShowingFrames();
                stopFollowing();
                return;
            default:
                return; // unknown messages are skipped, so the protocol can grow
        }
    }

    void Bridge::send(std::uint32_t type, const void* data, std::size_t size)
    {
        if (mClient < 0)
            return;
        if (mOut.size() - mOutSent + size > maxPending)
        {
            disconnect("client is not reading");
            return;
        }
        const std::uint32_t header[2] = { type, static_cast<std::uint32_t>(size) };
        const auto* h = reinterpret_cast<const unsigned char*>(header);
        mOut.insert(mOut.end(), h, h + sizeof header);
        const auto* d = static_cast<const unsigned char*>(data);
        mOut.insert(mOut.end(), d, d + size);
    }

    void Bridge::flush()
    {
        while (mClient >= 0 && mOutSent < mOut.size())
        {
#ifdef MSG_NOSIGNAL
            const int flags = MSG_NOSIGNAL;
#else
            const int flags = 0;
#endif
            const ssize_t n = ::send(mClient, mOut.data() + mOutSent, mOut.size() - mOutSent, flags);
            if (n > 0)
            {
                mOutSent += static_cast<std::size_t>(n);
                continue;
            }
            if (n < 0 && errno == EINTR)
                continue;
            if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
                break;
            disconnect(n < 0 ? std::strerror(errno) : "send failed");
            return;
        }
        if (mOutSent == mOut.size())
        {
            mOut.clear();
            mOutSent = 0;
        }
        else if (mOutSent > (1u << 20))
        {
            mOut.erase(mOut.begin(), mOut.begin() + static_cast<std::ptrdiff_t>(mOutSent));
            mOutSent = 0;
        }
    }

    void Bridge::sendState()
    {
        const MWWorld::Ptr player = MWBase::Environment::get().getWorld()->getPlayerPtr();
        const auto& pos = player.getRefData().getPosition();
        unsigned char msg[36];
        const MWWorld::Cell& cell = *player.getCell()->getCell();
        const std::uint32_t worldspace = hash32(cell.getWorldSpace().toString());
        const float water = cell.hasWater() ? cell.getWaterHeight() : std::numeric_limits<float>::quiet_NaN();
        const float values[5] = { pos.pos[0], pos.pos[1], pos.pos[2], pos.rot[2], water };
        std::memcpy(msg, &mGeneration, 4);
        std::memcpy(msg + 4, &worldspace, 4);
        std::memcpy(msg + 8, values, 20);
        const std::uint32_t flags = (cell.isExterior() || cell.isQuasiExterior()) ? 1u : 0u;
        std::memcpy(msg + 28, &flags, 4);
        std::memcpy(msg + 32, &mTeleports, 4);
        send(msgState, msg, sizeof msg);
    }

    void Bridge::answer(const Request& request)
    {
        std::vector<osg::Vec3f> vertices;
        try
        {
            vertices = MWBase::Environment::get().getWorld()->getRayCasting()->getCollisionTriangles(
                osg::Vec3f(request.mMin[0], request.mMin[1], request.mMin[2]),
                osg::Vec3f(request.mMax[0], request.mMax[1], request.mMax[2]));
        }
        catch (const std::exception& e)
        {
            Log(Debug::Warning) << "Bridge: region " << request.mId << ": " << e.what();
        }
        const auto ntris = static_cast<std::uint32_t>(vertices.size() / 3);
        std::vector<unsigned char> msg(16 + std::size_t(ntris) * 36);
        std::memcpy(msg.data(), &request.mId, 8);
        std::memcpy(msg.data() + 8, &mGeneration, 4);
        std::memcpy(msg.data() + 12, &ntris, 4);
        auto* out = msg.data() + 16;
        for (std::size_t i = 0; i < std::size_t(ntris) * 3; ++i, out += 12)
        {
            const float v[3] = { vertices[i].x(), vertices[i].y(), vertices[i].z() };
            std::memcpy(out, v, 12);
        }
        send(msgRegion, msg.data(), msg.size());
    }

    void Bridge::unmapFrames()
    {
        if (mFrames != nullptr)
            ::munmap(mFrames, mFramesSize);
        mFrames = nullptr;
        mFramesSize = 0;
        mFramesFile = 0;
    }

    void Bridge::showFrames()
    {
        // The client replaces the file when the size of its frames changes.
        const std::string path = mPath + ".frames";
        struct stat st;
        if (::stat(path.c_str(), &st) != 0)
            return;
        const std::uint64_t file = static_cast<std::uint64_t>(st.st_ino) ^ (static_cast<std::uint64_t>(st.st_dev) << 32);
        if (file != mFramesFile || static_cast<std::size_t>(st.st_size) != mFramesSize)
        {
            unmapFrames();
            if (static_cast<std::size_t>(st.st_size) < framesData)
                return;
            const int fd = ::open(path.c_str(), O_RDONLY);
            if (fd < 0)
                return;
            void* map = ::mmap(nullptr, static_cast<std::size_t>(st.st_size), PROT_READ, MAP_SHARED, fd, 0);
            ::close(fd);
            if (map == MAP_FAILED)
                return;
            const auto* header = static_cast<const FramesHeader*>(map);
            if (header->mMagic != framesMagic || header->mStride < header->mWidth * 4
                || framesData + frameSlots * std::size_t(header->mStride) * header->mHeight
                    > static_cast<std::size_t>(st.st_size))
            {
                ::munmap(map, static_cast<std::size_t>(st.st_size));
                return;
            }
            mFrames = map;
            mFramesSize = static_cast<std::size_t>(st.st_size);
            mFramesFile = file;
            Log(Debug::Info) << "Bridge: showing " << header->mWidth << "x" << header->mHeight << " frames from "
                             << path;
        }

        const auto* header = static_cast<const volatile FramesHeader*>(mFrames);
        const std::uint32_t sequence = header->mSequence;
        const std::uint32_t slot = header->mLatest;
        if (sequence == 0 || sequence == mLastFrame || slot >= frameSlots)
            return;
        mLastFrame = sequence;
        FrameSlot meta;
        std::memcpy(&meta, const_cast<const FrameSlot*>(&header->mSlots[slot]), sizeof meta);
        const unsigned width = header->mWidth;
        const unsigned height = header->mHeight;
        const std::size_t stride = header->mStride;
        if (!std::isfinite(meta.mPosition[0]) || !std::isfinite(meta.mPosition[1]) || !std::isfinite(meta.mPosition[2])
            || !std::isfinite(meta.mHeading) || !std::isfinite(meta.mPitch) || !(meta.mFovY > 1 && meta.mFovY < 179))
            return;

        MWBase::World* world = MWBase::Environment::get().getWorld();
        MWRender::Camera* camera = world->getCamera();
        if (!mShowingFrames)
        {
            // The client's frame shows the character in the player's place.
            camera->setMode(MWRender::Camera::Mode::Static, true);
            if (SceneUtil::PositionAttitudeTransform* node = world->getPlayerPtr().getRefData().getBaseNode())
            {
                mPlayerMask = node->getNodeMask();
                node->setNodeMask(0);
            }
            mShowingFrames = true;
            setForwardingInput(true);
        }
        camera->setStaticPosition(osg::Vec3d(meta.mPosition[0], meta.mPosition[1], meta.mPosition[2]));
        camera->setYaw(-meta.mHeading, true);
        camera->setPitch(meta.mPitch, true);
        camera->setRoll(meta.mRoll);
        world->getRenderingManager()->overrideFieldOfView(meta.mFovY);
        const bool hasSubject
            = std::isfinite(meta.mSubject[0]) && std::isfinite(meta.mSubject[1]) && std::isfinite(meta.mSubject[2]);
        if (mOverlaySink)
            mOverlaySink(static_cast<const unsigned char*>(mFrames) + framesData + slot * stride * height, width,
                height, stride, hasSubject ? meta.mSubject : nullptr);
    }

    void Bridge::stopShowingFrames()
    {
        if (!mShowingFrames)
            return;
        mShowingFrames = false;
        setForwardingInput(false);
        mLastFrame = 0;
        if (mOverlaySink)
            mOverlaySink(nullptr, 0, 0, 0, nullptr);
        if (!inGame())
            return;
        MWBase::World* world = MWBase::Environment::get().getWorld();
        world->getCamera()->setMode(MWRender::Camera::Mode::FirstPerson, true);
        world->getRenderingManager()->resetFieldOfView();
        if (SceneUtil::PositionAttitudeTransform* node = world->getPlayerPtr().getRefData().getBaseNode())
            node->setNodeMask(mPlayerMask);
    }

    void Bridge::setForwardingInput(bool forward)
    {
        if (forward == mForwardingInput)
            return;
        mForwardingInput = forward;
        mMouseDx = mMouseDy = 0;
        if (forward)
        {
            // The character the client shows is played from here: the keyboard, the mouse and the controllers go
            // to the client, while no OpenMW menu is open.
            SDL_SetEventFilter(&Bridge::eventFilter, this);
            // The pad is sent once a controller is used: a pad the client sees as disconnected and then connected,
            // or the other way, can pause its game.
            mPad = Pad{};
            mPadChanged = false;
            Log(Debug::Info) << "Bridge: forwarding input";
        }
        else
        {
            SDL_SetEventFilter(nullptr, nullptr);
            if (mClient >= 0)
                releaseAll();
            mKeysDown.reset();
            mButtonsDown = 0;
            Log(Debug::Info) << "Bridge: no longer forwarding input";
        }
    }

    void Bridge::releaseKey(int scancode)
    {
        if (scancode < 0 || static_cast<std::size_t>(scancode) >= mKeysDown.size() || !mKeysDown[scancode])
            return;
        mKeysDown[scancode] = false;
        const std::uint32_t msg[2] = { static_cast<std::uint32_t>(scancode), 0u };
        send(msgKey, msg, sizeof msg);
    }

    void Bridge::releaseButton(int sdlButton)
    {
        const std::int32_t button = sdlButton == SDL_BUTTON_LEFT ? 1
            : sdlButton == SDL_BUTTON_RIGHT                     ? 2
            : sdlButton == SDL_BUTTON_MIDDLE                    ? 3
                                                                : 0;
        if (button == 0 || !(mButtonsDown & (1u << button)))
            return;
        mButtonsDown &= ~(1u << button);
        const std::int32_t msg[3] = { 1, button, 0 };
        send(msgMouse, msg, sizeof msg);
    }

    void Bridge::releaseAll()
    {
        for (std::size_t k = 0; k < mKeysDown.size(); ++k)
            releaseKey(static_cast<int>(k));
        for (int button : { SDL_BUTTON_LEFT, SDL_BUTTON_RIGHT, SDL_BUTTON_MIDDLE })
            releaseButton(button);
    }

    int Bridge::eventFilter(void* bridge, SDL_Event* event)
    {
        return static_cast<Bridge*>(bridge)->forwardEvent(*event) ? 0 : 1;
    }

    bool Bridge::forwardEvent(const SDL_Event& event)
    {
        // Called where events are queued, possibly on another thread for events other than input: decide by type
        // before touching anything.
        switch (event.type)
        {
            case SDL_KEYDOWN:
            case SDL_KEYUP:
            case SDL_TEXTINPUT:
            case SDL_TEXTEDITING:
            case SDL_MOUSEMOTION:
            case SDL_MOUSEBUTTONDOWN:
            case SDL_MOUSEBUTTONUP:
            case SDL_MOUSEWHEEL:
            case SDL_CONTROLLERBUTTONDOWN:
            case SDL_CONTROLLERBUTTONUP:
            case SDL_CONTROLLERAXISMOTION:
                break;
            default:
                return false;
        }
        if (mClient < 0 || !mForwardingInput)
            return false;
        if (MWBase::Environment::get().getWindowManager()->isGuiMode())
        {
            // A key or button held when a menu opened is let go in the menu: the client must still hear that.
            if (event.type == SDL_KEYUP)
                releaseKey(event.key.keysym.scancode);
            else if (event.type == SDL_MOUSEBUTTONUP)
                releaseButton(event.button.button);
            return false;
        }

        switch (event.type)
        {
            case SDL_KEYDOWN:
            case SDL_KEYUP:
            {
                // OpenMW keeps its console key, Escape (its menu: saving, loading, options) and the system's
                // shortcuts.
                if (event.key.keysym.scancode == SDL_SCANCODE_GRAVE || event.key.keysym.scancode == SDL_SCANCODE_ESCAPE
                    || (event.key.keysym.mod & KMOD_GUI) != 0)
                    return false;
                if (event.type == SDL_KEYDOWN && event.key.repeat == 0
                    && event.key.keysym.scancode == static_cast<SDL_Scancode>(mActivateKey))
                    mActivate = true;
                if (event.key.repeat == 0)
                {
                    const auto scancode = static_cast<std::size_t>(event.key.keysym.scancode);
                    if (event.type == SDL_KEYUP)
                        releaseKey(event.key.keysym.scancode);
                    else
                    {
                        if (scancode < mKeysDown.size())
                            mKeysDown[scancode] = true;
                        const std::uint32_t msg[2] = { static_cast<std::uint32_t>(scancode), 1u };
                        send(msgKey, msg, sizeof msg);
                    }
                }
                return true;
            }
            case SDL_TEXTINPUT:
            case SDL_TEXTEDITING:
                return true;
            case SDL_MOUSEMOTION:
                mMouseDx += event.motion.xrel;
                mMouseDy += event.motion.yrel;
                return true;
            case SDL_MOUSEBUTTONDOWN:
            case SDL_MOUSEBUTTONUP:
            {
                const std::int32_t button = event.button.button == SDL_BUTTON_LEFT ? 1
                    : event.button.button == SDL_BUTTON_RIGHT                     ? 2
                    : event.button.button == SDL_BUTTON_MIDDLE                    ? 3
                                                                                  : 0;
                if (event.type == SDL_MOUSEBUTTONUP)
                    releaseButton(event.button.button);
                else if (button != 0)
                {
                    mButtonsDown |= 1u << button;
                    const std::int32_t msg[3] = { 1, button, 1 };
                    send(msgMouse, msg, sizeof msg);
                }
                return true;
            }
            case SDL_MOUSEWHEEL:
            {
                const std::int32_t msg[3] = { 2, event.wheel.y * 120, 0 };
                send(msgMouse, msg, sizeof msg);
                return true;
            }
            case SDL_CONTROLLERBUTTONDOWN:
            case SDL_CONTROLLERBUTTONUP:
            {
                const std::uint16_t bit = xinputButton(event.cbutton.button);
                if (event.type == SDL_CONTROLLERBUTTONDOWN)
                    mPad.mButtons |= bit;
                else
                    mPad.mButtons &= ~bit;
                mPad.mConnected = 1;
                mPadChanged = true;
                return true;
            }
            case SDL_CONTROLLERAXISMOTION:
            {
                const std::int16_t value = event.caxis.value;
                const auto trigger = static_cast<std::uint8_t>(std::clamp(value / 128, 0, 255));
                switch (event.caxis.axis)
                {
                    case SDL_CONTROLLER_AXIS_LEFTX:
                        mPad.mLeftX = value;
                        break;
                    case SDL_CONTROLLER_AXIS_LEFTY:
                        mPad.mLeftY = flipAxis(value);
                        break;
                    case SDL_CONTROLLER_AXIS_RIGHTX:
                        mPad.mRightX = value;
                        break;
                    case SDL_CONTROLLER_AXIS_RIGHTY:
                        mPad.mRightY = flipAxis(value);
                        break;
                    case SDL_CONTROLLER_AXIS_TRIGGERLEFT:
                        mPad.mLeftTrigger = trigger;
                        break;
                    case SDL_CONTROLLER_AXIS_TRIGGERRIGHT:
                        mPad.mRightTrigger = trigger;
                        break;
                }
                mPad.mConnected = 1;
                mPadChanged = true;
                return true;
            }
        }
        return false;
    }

    void Bridge::runScript()
    {
        if (mScript.empty())
            return;
        const double now = std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count();
        if (mScriptStart < 0)
            mScriptStart = now;
        while (!mScript.empty() && now - mScriptStart >= mScript.front().mTime)
        {
            const ScriptedKey key = mScript.front();
            mScript.erase(mScript.begin());
            SDL_Event event{};
            if (key.mMove)
            {
                Log(Debug::Info) << "Bridge: scripted mouse move " << key.mDx << "," << key.mDy;
                event.type = SDL_MOUSEMOTION;
                event.motion.xrel = key.mDx;
                event.motion.yrel = key.mDy;
                SDL_PushEvent(&event);
                continue;
            }
            Log(Debug::Info) << "Bridge: scripted key " << key.mScancode << (key.mDown ? " down" : " up");
            // Through SDL's queue, so that it is forwarded like a key pressed in the window.
            event.type = key.mDown ? SDL_KEYDOWN : SDL_KEYUP;
            event.key.state = key.mDown ? SDL_PRESSED : SDL_RELEASED;
            event.key.keysym.scancode = static_cast<SDL_Scancode>(key.mScancode);
            event.key.keysym.sym = SDL_GetKeyFromScancode(event.key.keysym.scancode);
            SDL_PushEvent(&event);
        }
    }

    void Bridge::sendInput()
    {
        if (!mForwardingInput)
            return;
        runScript();
        if (mMouseDx != 0 || mMouseDy != 0)
        {
            const std::int32_t msg[3] = { 0, mMouseDx, mMouseDy };
            send(msgMouse, msg, sizeof msg);
            mMouseDx = mMouseDy = 0;
        }
        if (mPadChanged)
        {
            static_assert(sizeof(Pad) == 16);
            send(msgPad, &mPad, sizeof mPad);
            mPadChanged = false;
        }
    }

    void Bridge::update()
    {
        if (mListen < 0)
            return;
        accept();
        if (mClient < 0 || !receive())
            return;

        // The client draws its frames at the size OpenMW draws its 3D scene at, which the resolution scale reduces.
        int viewWidth = 0, viewHeight = 0;
        if (mViewSize)
            mViewSize(viewWidth, viewHeight);
        else
        {
            viewWidth = Settings::video().mResolutionX;
            viewHeight = Settings::video().mResolutionY;
        }
        if (viewWidth > 0 && viewHeight > 0 && (viewWidth != mSentViewWidth || viewHeight != mSentViewHeight))
        {
            mSentViewWidth = viewWidth;
            mSentViewHeight = viewHeight;
            const std::uint32_t msg[2] = { static_cast<std::uint32_t>(viewWidth), static_cast<std::uint32_t>(viewHeight) };
            send(msgView, msg, sizeof msg);
            Log(Debug::Info) << "Bridge: asking for " << viewWidth << "x" << viewHeight << " frames";
        }

        if (inGame())
        {
            MWBase::World* world = MWBase::Environment::get().getWorld();
            if (mFollowing && mHaveLastPose
                && (world->getPlayerPtr().getRefData().getPosition().asVec3() - mLastPose).length2() > 64.f * 64.f)
            {
                // Something else moved the player (a door, a script): the client follows it there.
                ++mTeleports;
                mHavePose = false;
                mLastPose = world->getPlayerPtr().getRefData().getPosition().asVec3();
                ++mGeneration;
                sendState();
                Log(Debug::Info) << "Bridge: the player was moved to " << mLastPose.x() << ", " << mLastPose.y()
                                 << ", " << mLastPose.z() << " in " << world->getPlayerPtr().getCell()->getCell()->getDescription();
            }
            if (mHavePose)
            {
                MWWorld::Ptr player = world->getPlayerPtr();
                if (!mFollowing)
                {
                    // The client owns the player's movement: OpenMW's physics must not push or drop it, and
                    // OpenMW's blows go to the client's character (guardHealth).
                    world->setActorCollisionMode(player, false, false);
                    mFollowing = true;
                }
                player = world->moveObject(player, osg::Vec3f(mPose[0], mPose[1], mPose[2]));
                osg::Vec3f rot = player.getRefData().getPosition().asRotationVec3();
                rot.z() = mPose[3];
                world->rotateObject(player, rot, MWBase::RotationFlag_none);
                mHavePose = false;
                mLastPose = player.getRefData().getPosition().asVec3();
                mHaveLastPose = true;
                swimSounds(player);
            }

            // The loaded collision changes with the active cells; a new generation tells the client to ask again.
            std::uint64_t key = 1469598103934665603ull;
            for (const MWWorld::CellStore* cell : world->getActiveCells())
                key = (key ^ reinterpret_cast<std::uintptr_t>(cell)) * 1099511628211ull;
            key ^= hash32(world->getPlayerPtr().getCell()->getCell()->getWorldSpace().toString());
            if (key != mCellsKey)
            {
                mCellsKey = key;
                ++mGeneration;
                sendState();
            }

            if (mFollowing)
                guardHealth(world->getPlayerPtr());
            if (mActivate)
            {
                mActivate = false;
                if (mFollowing)
                    activate();
            }
            if (mFollowing)
                showFrames();
            sendInput();

            for (int i = 0; i < requestsPerFrame && !mRequests.empty() && mClient >= 0; ++i)
            {
                answer(mRequests.front());
                mRequests.erase(mRequests.begin());
            }
        }
        flush();
    }
#endif
}
