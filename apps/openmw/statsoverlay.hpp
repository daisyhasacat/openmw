#ifndef OPENMW_APPS_OPENMW_STATSOVERLAY_H
#define OPENMW_APPS_OPENMW_STATSOVERLAY_H

#include <osgGA/GUIEventHandler>

namespace MyGUI
{
    class TextBox;
    class Widget;
}

namespace Metal
{
    class Viewer;
}

namespace OMW
{
    /// Frame rate and timing overlay for the Metal renderer, which cannot draw OSG's on-screen stats.
    /// F3 cycles through frame rate, detailed timings, and hidden.
    class StatsOverlay final : public osgGA::GUIEventHandler
    {
    public:
        explicit StatsOverlay(Metal::Viewer& viewer);

        bool handle(const osgGA::GUIEventAdapter& event, osgGA::GUIActionAdapter& action) override;

        void toggleFrameRate();

        /// Refreshes the overlay. Call once per frame, after the update traversal.
        void update();

        /// Destroys the widgets. Must be called before MyGUI shuts down.
        void shutdown();

    private:
        enum class Page
        {
            Hidden,
            FrameRate,
            Detailed,
        };

        ~StatsOverlay() override;

        void setPage(Page page);

        Metal::Viewer& mViewer;
        Page mPage = Page::Hidden;
        bool mKeyHeld = false;
        MyGUI::Widget* mBackground = nullptr;
        MyGUI::TextBox* mText = nullptr;
        double mLastRefresh = 0;
        // Moving averages of the renderer's timings, in seconds.
        double mGpuTime = 0;
        double mCullTime = 0;
        double mEncodeTime = 0;
    };
}

#endif
