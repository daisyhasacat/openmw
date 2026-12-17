#ifndef OPENMW_APPS_OPENMW_BRIDGE_H
#define OPENMW_APPS_OPENMW_BRIDGE_H

#include <bitset>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <vector>

#include <osg/Vec3f>

union SDL_Event;

namespace MWWorld
{
    class Ptr;
}

namespace OMW
{
    /// A local socket through which another program (the A Hat in Time port) reads the collision around the
    /// player and moves the player. Started when OPENMW_BRIDGE_SOCKET names a Unix socket path; one client at a
    /// time. Polled from the main thread once per frame. The client may also publish frames of its own, with the
    /// camera they were drawn from, in a shared file next to the socket; they are drawn over the scene from that
    /// camera, in place of the player. See docs/game-bridge.md for the protocol.
    class Bridge
    {
    public:
        static std::unique_ptr<Bridge> create();

        explicit Bridge(std::string path);
        ~Bridge();

        void update();

        /// Receives the client's frames (BGRA, premultiplied, top row first), or null when there are none, and
        /// the world position of what they show (null if unknown), for the scene to hide it behind nearer things.
        using OverlaySink = std::function<void(
            const void* pixels, unsigned width, unsigned height, std::size_t bytesPerRow, const float* subject)>;
        void setOverlaySink(OverlaySink sink) { mOverlaySink = std::move(sink); }
        // The size OpenMW renders at, in pixels; the client renders its frames at it too (VIEW).
        using ViewSize = std::function<void(int& width, int& height)>;
        void setViewSize(ViewSize size) { mViewSize = std::move(size); }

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
        void showFrames();
        void stopShowingFrames();
        void stopFollowing();
        void hit(const osg::Vec3f& centre, float radius, float damage);
        void activate();
        void swimSounds(const MWWorld::Ptr& player);
        void guardHealth(const MWWorld::Ptr& player);
        void unmapFrames();
        void setForwardingInput(bool forward);
        bool forwardEvent(const SDL_Event& event);
        void releaseKey(int scancode);
        void releaseButton(int sdlButton);
        void releaseAll();
        void sendInput();
        static int eventFilter(void* bridge, SDL_Event* event);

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
        // While following, the player's health is held far above its maximum, so that no blow kills it, and what
        // it loses goes to the client's character (HURT); the health it had comes back after.
        bool mHealthGuarded = false;
        float mSavedHealth = 0;
        // Moves of the player by anything but POSE (a door, a script): POSEs from before the latest are stale
        std::uint32_t mTeleports = 0;
        osg::Vec3f mLastPose;
        bool mHaveLastPose = false;
        // OPENMW_BRIDGE_ACTIVATE: the key (SDL scancode) that also activates what the character faces
        int mActivateKey = 8; // E
        bool mActivate = false;
        // Morrowind's splash and swim strokes for the character, whose own water makes no sound
        bool mInWater = false;
        bool mStrokeLeft = false;
        double mNextStroke = 0;
        osg::Vec3f mLastStrokePos;

        OverlaySink mOverlaySink;
        ViewSize mViewSize;
        int mSentViewWidth = 0;
        int mSentViewHeight = 0;
        void* mFrames = nullptr;
        std::size_t mFramesSize = 0;
        std::uint64_t mFramesFile = 0;
        std::uint32_t mLastFrame = 0;
        bool mShowingFrames = false;
        unsigned mPlayerMask = 0;

        // Input for the client's character while its frames are shown (see docs/game-bridge.md)
        bool mForwardingInput = false;
        int mMouseDx = 0;
        int mMouseDy = 0;
        struct Pad
        {
            std::uint8_t mConnected = 0, mLeftTrigger = 0, mRightTrigger = 0, mUnused = 0;
            std::uint16_t mButtons = 0, mUnused2 = 0;
            std::int16_t mLeftX = 0, mLeftY = 0, mRightX = 0, mRightY = 0;
        } mPad;
        bool mPadChanged = false;
        std::bitset<512> mKeysDown; // keys and buttons sent down, so that their release is sent even from a menu
        unsigned mButtonsDown = 0;
        // OPENMW_BRIDGE_INPUT: keys pressed and the mouse moved on a schedule, for testing
        // ("seconds:down|up:scancode;seconds:move:dx,dy;...")
        struct ScriptedKey
        {
            double mTime;
            bool mDown;
            int mScancode;
            bool mMove = false;
            int mDx = 0, mDy = 0;
        };
        std::vector<ScriptedKey> mScript;
        double mScriptStart = -1;
        void runScript();
    };
}

#endif
