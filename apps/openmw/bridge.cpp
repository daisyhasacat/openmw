#include "bridge.hpp"

#include <cmath>
#include <cstdlib>
#include <cstring>
#include <exception>

#include <osg/Vec3f>

#include <components/debug/debuglog.hpp>

#include "mwbase/environment.hpp"
#include "mwbase/statemanager.hpp"
#include "mwbase/world.hpp"
#include "mwphysics/raycasting.hpp"
#include "mwrender/camera.hpp"
#include "mwrender/renderingmanager.hpp"
#include "mwworld/cell.hpp"
#include "mwworld/cellstore.hpp"
#include "mwworld/ptr.hpp"

#include <components/sceneutil/positionattitudetransform.hpp>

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
        constexpr std::uint32_t msgPose = 3; // { f32 position[3]; f32 yaw }
        constexpr std::uint32_t msgRelease = 4; // {}
        constexpr std::uint32_t msgState = 0x81; // { u32 generation; u32 worldspace; f32 position[3]; f32 yaw }
        constexpr std::uint32_t msgRegion = 0x82; // { u64 id; u32 generation; u32 ntris; f32 xyz[9 * ntris] }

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
        mRequests.clear();
        stopShowingFrames();
        unmapFrames();
        if (mFollowing && inGame())
        {
            MWBase::World* world = MWBase::Environment::get().getWorld();
            world->setActorCollisionMode(world->getPlayerPtr(), true, true);
        }
        mFollowing = false;
        mHavePose = false;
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
                    std::memcpy(mPose, data, 16);
                    mHavePose = std::isfinite(mPose[0]) && std::isfinite(mPose[1]) && std::isfinite(mPose[2])
                        && std::isfinite(mPose[3]);
                }
                return;
            case msgRelease:
                mHavePose = false;
                stopShowingFrames();
                if (mFollowing && inGame())
                {
                    MWBase::World* world = MWBase::Environment::get().getWorld();
                    world->setActorCollisionMode(world->getPlayerPtr(), true, true);
                }
                mFollowing = false;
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
        unsigned char msg[24];
        const std::uint32_t worldspace = hash32(player.getCell()->getCell()->getWorldSpace().toString());
        const float values[4] = { pos.pos[0], pos.pos[1], pos.pos[2], pos.rot[2] };
        std::memcpy(msg, &mGeneration, 4);
        std::memcpy(msg + 4, &worldspace, 4);
        std::memcpy(msg + 8, values, 16);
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

    void Bridge::update()
    {
        if (mListen < 0)
            return;
        accept();
        if (mClient < 0 || !receive())
            return;

        if (inGame())
        {
            MWBase::World* world = MWBase::Environment::get().getWorld();
            if (mHavePose)
            {
                MWWorld::Ptr player = world->getPlayerPtr();
                if (!mFollowing)
                {
                    // The client owns the player's movement: OpenMW's physics must not push or drop it.
                    world->setActorCollisionMode(player, false, false);
                    mFollowing = true;
                }
                player = world->moveObject(player, osg::Vec3f(mPose[0], mPose[1], mPose[2]));
                osg::Vec3f rot = player.getRefData().getPosition().asRotationVec3();
                rot.z() = mPose[3];
                world->rotateObject(player, rot, MWBase::RotationFlag_none);
                mHavePose = false;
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
                showFrames();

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
