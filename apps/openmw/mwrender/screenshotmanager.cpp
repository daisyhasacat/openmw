#include "screenshotmanager.hpp"

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <memory>
#include <mutex>
#include <sstream>

#include <osgDB/Registry>

#include <components/debug/debuglog.hpp>
#include <components/stereo/multiview.hpp>
#include <components/stereo/stereomanager.hpp>

#ifdef OPENMW_RENDERER_METAL
#include <components/metal/renderer.hpp>
#include <components/metal/viewer.hpp>
#endif

#include "../mwbase/environment.hpp"
#include "../mwbase/world.hpp"

#include "postprocessor.hpp"

namespace MWRender
{
    namespace
    {
        // Crops to the aspect ratio of w*h around the center, as ReadImageFromFramebufferCallback does, and scales to
        // w*h. An image already of that size is returned as is.
        osg::ref_ptr<osg::Image> cropAndScale(const osg::Image& frame, int w, int h)
        {
            const int screenW = frame.s();
            const int screenH = frame.t();
            if (screenW == w && screenH == h)
                return const_cast<osg::Image*>(&frame);
            const double imageAspect = double(w) / double(h);
            const int leftPadding = std::max(0, static_cast<int>(screenW - screenH * imageAspect) / 2);
            const int topPadding = std::max(0, static_cast<int>(screenH - screenW / imageAspect) / 2);
            const int width = screenW - leftPadding * 2;
            const int height = screenH - topPadding * 2;
            if (width <= 0 || height <= 0 || frame.getPixelFormat() != GL_RGB)
                return nullptr;

            osg::ref_ptr<osg::Image> image = new osg::Image;
            image->allocateImage(width, height, 1, GL_RGB, GL_UNSIGNED_BYTE);
            for (int row = 0; row < height; ++row)
                std::memcpy(image->data(0, row), frame.data(leftPadding, topPadding + row),
                    static_cast<std::size_t>(width) * 3);
            image->scaleImage(w, h, 1);
            return image;
        }
    }

    class NotifyDrawCompletedCallback : public osg::Camera::DrawCallback
    {
    public:
        NotifyDrawCompletedCallback()
            : mDone(false)
            , mFrame(0)
        {
        }

        void operator()(osg::RenderInfo& renderInfo) const override
        {
            std::lock_guard<std::mutex> lock(mMutex);
            if (renderInfo.getState()->getFrameStamp()->getFrameNumber() >= mFrame && !mDone)
            {
                mDone = true;
                mCondition.notify_one();
            }
        }

        void waitTillDone()
        {
            std::unique_lock<std::mutex> lock(mMutex);
            if (mDone)
                return;
            mCondition.wait(lock);
        }

        void reset(unsigned int frame)
        {
            std::lock_guard<std::mutex> lock(mMutex);
            mDone = false;
            mFrame = frame;
        }

        mutable std::condition_variable mCondition;
        mutable std::mutex mMutex;
        mutable bool mDone;
        unsigned int mFrame;
    };

    class ReadImageFromFramebufferCallback : public osg::Drawable::DrawCallback
    {
    public:
        ReadImageFromFramebufferCallback(osg::Image* image, int width, int height)
            : mWidth(width)
            , mHeight(height)
            , mImage(image)
        {
        }
        void drawImplementation(osg::RenderInfo& renderInfo, const osg::Drawable* /*drawable*/) const override
        {
            int screenW = static_cast<int>(renderInfo.getCurrentCamera()->getViewport()->width());
            int screenH = static_cast<int>(renderInfo.getCurrentCamera()->getViewport()->height());
            if (Stereo::getStereo())
            {
                auto eyeRes = Stereo::Manager::instance().eyeResolution();
                screenW = eyeRes.x();
                screenH = eyeRes.y();
            }
            double imageaspect = double(mWidth) / double(mHeight);
            int leftPadding = std::max(0, static_cast<int>(screenW - screenH * imageaspect) / 2);
            int topPadding = std::max(0, static_cast<int>(screenH - screenW / imageaspect) / 2);
            int width = screenW - leftPadding * 2;
            int height = screenH - topPadding * 2;

            mImage->readPixels(leftPadding, topPadding, width, height, GL_RGB, GL_UNSIGNED_BYTE);
            mImage->scaleImage(mWidth, mHeight, 1);
        }

    private:
        int mWidth;
        int mHeight;
        osg::ref_ptr<osg::Image> mImage;
    };

    ScreenshotManager::ScreenshotManager(osgViewer::Viewer* viewer)
        : mViewer(viewer)
        , mDrawCompleteCallback(new NotifyDrawCompletedCallback)
    {
    }

    ScreenshotManager::~ScreenshotManager() {}

#ifdef OPENMW_RENDERER_METAL
    // Metal runs no OpenGL draw callbacks, so the OpenGL path below would wait forever. Ask the renderer for the
    // scene without the GUI instead.
    ScreenshotManager::Screenshot ScreenshotManager::requestScreenshot(int /*w*/, int /*h*/)
    {
        // Shared with the renderer, which fulfils it on a Metal completion thread once the frame is done.
        auto promise = std::make_shared<std::promise<osg::ref_ptr<osg::Image>>>();
        Screenshot screenshot = promise->get_future().share();

        auto* viewer = dynamic_cast<Metal::Viewer*>(mViewer.get());
        Metal::Renderer* renderer = viewer != nullptr ? viewer->getRenderer() : nullptr;
        if (renderer == nullptr)
        {
            promise->set_value(nullptr);
            return screenshot;
        }
        renderer->requestCapture(
            [promise](osg::ref_ptr<osg::Image> frame) { promise->set_value(std::move(frame)); }, false);
        return screenshot;
    }

    void ScreenshotManager::waitForScreenshot(const Screenshot& screenshot)
    {
        // The first capture can take a few frames, until the layer hands out a readable drawable.
        for (int attempt = 0; attempt < 20; ++attempt)
        {
            if (screenshot.wait_for(std::chrono::seconds(0)) == std::future_status::ready)
                return;
            mViewer->eventTraversal();
            mViewer->updateTraversal();
            mViewer->renderingTraversals();
            mViewer->advance(mViewer->getFrameStamp()->getSimulationTime());
            if (screenshot.wait_for(std::chrono::milliseconds(100)) == std::future_status::ready)
                return;
        }
        Log(Debug::Warning) << "Metal: timed out waiting for a screenshot";
    }

    void ScreenshotManager::screenshot(osg::Image* image, int w, int h)
    {
        const Screenshot screenshot = requestScreenshot(w, h);
        waitForScreenshot(screenshot);
        if (screenshot.wait_for(std::chrono::seconds(0)) != std::future_status::ready || screenshot.get() == nullptr)
            return;
        const osg::ref_ptr<osg::Image> cropped = cropAndScale(*screenshot.get(), w, h);
        if (cropped == nullptr)
            return;
        image->allocateImage(cropped->s(), cropped->t(), 1, GL_RGB, GL_UNSIGNED_BYTE);
        std::memcpy(image->data(), cropped->data(), cropped->getTotalSizeInBytes());
    }
#else
    void ScreenshotManager::screenshot(osg::Image* image, int w, int h)
    {
        osg::Camera* camera = MWBase::Environment::get().getWorld()->getPostProcessor()->getHUDCamera();
        osg::ref_ptr<osg::Drawable> tempDrw = new osg::Drawable;
        tempDrw->setDrawCallback(new ReadImageFromFramebufferCallback(image, w, h));
        tempDrw->setCullingActive(false);
        tempDrw->getOrCreateStateSet()->setRenderBinDetails(100, "RenderBin",
            osg::StateSet::USE_RENDERBIN_DETAILS); // so its after all scene bins but before POST_RENDER gui camera
        camera->addChild(tempDrw);

        // Ref https://gitlab.com/OpenMW/openmw/-/issues/6013
        mDrawCompleteCallback->reset(mViewer->getFrameStamp()->getFrameNumber());
        mViewer->getCamera()->setFinalDrawCallback(mDrawCompleteCallback);
        mViewer->eventTraversal();
        mViewer->updateTraversal();
        mViewer->renderingTraversals();
        mDrawCompleteCallback->waitTillDone();

        // now that we've "used up" the current frame, get a fresh frame number for the next frame() following after the
        // screenshot is completed
        mViewer->advance(mViewer->getFrameStamp()->getSimulationTime());
        camera->removeChild(tempDrw);
    }

    ScreenshotManager::Screenshot ScreenshotManager::requestScreenshot(int w, int h)
    {
        // OpenGL reads the screenshot back while rendering a frame here, so it is ready at once.
        osg::ref_ptr<osg::Image> image = new osg::Image;
        screenshot(image.get(), w, h);
        std::promise<osg::ref_ptr<osg::Image>> promise;
        promise.set_value(image->data() != nullptr ? image : nullptr);
        return promise.get_future().share();
    }

    void ScreenshotManager::waitForScreenshot(const Screenshot& /*screenshot*/) {}
#endif

    std::vector<char> encodeScreenshot(const osg::Image& frame, int w, int h)
    {
        const osg::ref_ptr<osg::Image> image = cropAndScale(frame, w, h);
        if (image == nullptr)
            return {};

        osgDB::ReaderWriter* readerwriter = osgDB::Registry::instance()->getReaderWriterForExtension("jpg");
        if (!readerwriter)
        {
            Log(Debug::Error) << "Error: Unable to write screenshot, can't find a jpg ReaderWriter";
            return {};
        }

        std::ostringstream ostream;
        osgDB::ReaderWriter::WriteResult result = readerwriter->writeImage(*image, ostream);
        if (!result.success())
        {
            Log(Debug::Error) << "Error: Unable to write screenshot: " << result.message() << " code "
                              << result.status();
            return {};
        }

        const std::string data = ostream.str();
        return std::vector<char>(data.begin(), data.end());
    }
}
