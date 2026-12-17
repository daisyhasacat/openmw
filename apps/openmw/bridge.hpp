#ifndef OPENMW_APPS_OPENMW_BRIDGE_H
#define OPENMW_APPS_OPENMW_BRIDGE_H

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace OMW
{
    /// A local socket through which another program (the A Hat in Time port) reads the collision around the
    /// player and moves the player. Started when OPENMW_BRIDGE_SOCKET names a Unix socket path; one client at a
    /// time. Polled from the main thread once per frame. See docs/game-bridge.md for the protocol.
    class Bridge
    {
    public:
        static std::unique_ptr<Bridge> create();

        explicit Bridge(std::string path);
        ~Bridge();

        void update();

    private:
        struct Request
        {
            std::uint64_t mId;
            float mMin[3];
            float mMax[3];
        };

        void accept();
        void disconnect(const char* reason);
        bool receive();
        void handle(std::uint32_t type, const unsigned char* data, std::uint32_t size);
        void send(std::uint32_t type, const void* data, std::size_t size);
        void flush();
        void sendState();
        void answer(const Request& request);

        std::string mPath;
        int mListen = -1;
        int mClient = -1;
        std::vector<unsigned char> mIn;
        std::vector<unsigned char> mOut;
        std::size_t mOutSent = 0;
        std::vector<Request> mRequests;
        std::uint32_t mGeneration = 0;
        std::uint64_t mCellsKey = 0;
        bool mHavePose = false;
        float mPose[4] = {};
        bool mFollowing = false;
    };
}

#endif
