#ifndef MWRENDER_SCREENSHOTMANAGER_H
#define MWRENDER_SCREENSHOTMANAGER_H

#include <future>
#include <vector>

#include <osg/Image>
#include <osg/ref_ptr>

#include <osgViewer/Viewer>

namespace MWRender
{
    class NotifyDrawCompletedCallback;

    class ScreenshotManager
    {
    public:
        ScreenshotManager(osgViewer::Viewer* viewer);
        ~ScreenshotManager();

        void screenshot(osg::Image* image, int w, int h);

        /// A captured frame, or null when no capture could be made. It may be larger than the size it was requested
        /// for; encodeScreenshot crops and scales it.
        using Screenshot = std::shared_future<osg::ref_ptr<osg::Image>>;

        /// Requests a screenshot of the scene without the GUI, as for saved games. With Metal it arrives once the next
        /// frame has rendered, so the caller does not have to wait for it.
        Screenshot requestScreenshot(int w, int h);

        /// Renders frames until a requested screenshot has arrived, for callers that cannot wait for the next frame.
        void waitForScreenshot(const Screenshot& screenshot);

    private:
        osg::ref_ptr<osgViewer::Viewer> mViewer;
        osg::ref_ptr<NotifyDrawCompletedCallback> mDrawCompleteCallback;
    };

    /// Crops a frame to the aspect ratio of w*h around its center, scales it to w*h and encodes it as JPEG. Empty on
    /// failure. Safe to call from any thread.
    std::vector<char> encodeScreenshot(const osg::Image& frame, int w, int h);
}

#endif
