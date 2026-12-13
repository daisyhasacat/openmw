#include "statsoverlay.hpp"

#ifdef __APPLE__
#include <TargetConditionals.h>
#endif

#include <format>
#include <string>

#include <MyGUI_Gui.h>
#include <MyGUI_RenderManager.h>
#include <MyGUI_TextBox.h>

#include <osg/Stats>
#include <osg/Timer>

#include <components/metal/renderer.hpp>
#include <components/metal/viewer.hpp>

#include "profile.hpp"

namespace OMW
{
    namespace
    {
        constexpr double sRefreshInterval = 0.25;
        // Weight of the newest sample in the moving averages of renderer timings.
        constexpr double sSmoothing = 0.1;
        constexpr int sMargin = 8;
        constexpr int sPadding = 6;

        double getAverage(const osg::Stats& stats, const std::string& name)
        {
            double value = 0;
            stats.getAveragedAttribute(name, value);
            return value;
        }

        std::string formatTimeLine(std::string_view label, double seconds)
        {
            return std::format("{:<12}{:7.2f} ms\n", label, seconds * 1000);
        }
    }

    StatsOverlay::StatsOverlay(Metal::Viewer& viewer)
        : mViewer(viewer)
    {
    }

    StatsOverlay::~StatsOverlay() = default;

    bool StatsOverlay::handle(const osgGA::GUIEventAdapter& event, osgGA::GUIActionAdapter& /*action*/)
    {
        if (event.getKey() != osgGA::GUIEventAdapter::KEY_F3)
            return false;

        // Key repeats arrive as further key presses, so only act on the first one.
        if (event.getEventType() == osgGA::GUIEventAdapter::KEYUP)
        {
            mKeyHeld = false;
            return true;
        }
        if (event.getEventType() != osgGA::GUIEventAdapter::KEYDOWN || mKeyHeld)
            return false;
        mKeyHeld = true;

        switch (mPage)
        {
            case Page::Hidden:
                setPage(Page::FrameRate);
                break;
            case Page::FrameRate:
                setPage(Page::Detailed);
                break;
            case Page::Detailed:
                setPage(Page::Hidden);
                break;
        }
        return true;
    }

    void StatsOverlay::toggleFrameRate()
    {
        setPage(mPage == Page::FrameRate ? Page::Hidden : Page::FrameRate);
    }

    void StatsOverlay::setPage(Page page)
    {
        mPage = page;

        osg::Stats* stats = mViewer.getViewerStats();
        stats->collectStats("frame_rate", page != Page::Hidden);
        stats->collectStats("event", page == Page::Detailed);
        stats->collectStats("update", page == Page::Detailed);
        stats->collectStats("engine", page == Page::Detailed);

        if (page == Page::Hidden)
        {
            if (mBackground != nullptr)
                mBackground->setVisible(false);
            return;
        }

        if (mBackground == nullptr)
        {
            mBackground = MyGUI::Gui::getInstance().createWidget<MyGUI::Widget>(
                "BlackBG", MyGUI::IntCoord(0, 0, 1, 1), MyGUI::Align::Default, "Debug");
            mBackground->setNeedMouseFocus(false);

            mText = mBackground->createWidget<MyGUI::TextBox>(
                "NormalText", MyGUI::IntCoord(sPadding, sPadding, 1, 1), MyGUI::Align::Default);
            mText->setFontName("MonoFont");
            mText->setTextColour(MyGUI::Colour::White);
            mText->setNeedMouseFocus(false);
        }

        mBackground->setVisible(true);
        mLastRefresh = 0;
    }

    void StatsOverlay::update()
    {
        if (mPage == Page::Hidden || mText == nullptr || mViewer.getRenderer() == nullptr)
            return;

        const Metal::FrameStatistics frame = mViewer.getRenderer()->getFrameStatistics();
        mGpuTime += (frame.mGpuTime - mGpuTime) * sSmoothing;
        mCullTime += (frame.mCullTime - mCullTime) * sSmoothing;
        mEncodeTime += (frame.mEncodeTime - mEncodeTime) * sSmoothing;

        const double now = osg::Timer::instance()->time_s();
        if (now - mLastRefresh < sRefreshInterval)
            return;
        mLastRefresh = now;

        const osg::Stats& stats = *mViewer.getViewerStats();
        const double frameRate = getAverage(stats, "Frame rate");

        std::string text = std::format("FPS {:.1f} ({:.2f} ms)\n", frameRate, frameRate > 0 ? 1000 / frameRate : 0.0);
        text += std::format(
            "Draws {}  Textures {}  Pipelines {}\n", frame.mDrawCalls, frame.mTextures, frame.mPipelines);

        if (mPage == Page::Detailed)
        {
            text += '\n';
            text += formatTimeLine("GPU", mGpuTime);
            text += formatTimeLine("Cull", mCullTime);
            text += formatTimeLine("Encode", mEncodeTime);
            text += formatTimeLine("Event", getAverage(stats, "Event traversal time taken"));
            text += formatTimeLine("Update", getAverage(stats, "Update traversal time taken"));
            forEachUserStatsValue(
                [&](const UserStats& value) { text += formatTimeLine(value.mLabel, getAverage(stats, value.mTaken)); });
        }

        if (!text.empty() && text.back() == '\n')
            text.pop_back();
        mText->setCaption(text);

        const MyGUI::IntSize textSize = mText->getTextSize();
        const MyGUI::IntSize viewSize = MyGUI::RenderManager::getInstance().getViewSize();
        const int width = textSize.width + 2 * sPadding;
        const int height = textSize.height + 2 * sPadding;
        mText->setSize(textSize);
#if defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE
        // The touch toolbar occupies the top center of the screen.
        const int y = viewSize.height - height - sMargin;
#else
        const int y = sMargin;
#endif
        mBackground->setCoord((viewSize.width - width) / 2, y, width, height);
    }

    void StatsOverlay::shutdown()
    {
        if (mBackground != nullptr && MyGUI::Gui::getInstancePtr() != nullptr)
            MyGUI::Gui::getInstance().destroyWidget(mBackground);
        mBackground = nullptr;
        mText = nullptr;
    }
}
