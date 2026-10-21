#include "viewer.hpp"

#include <osg/Stats>

#include "renderer.hpp"

namespace Metal
{
    Viewer::Viewer() = default;

    Viewer::~Viewer() = default;

    void Viewer::setRenderer(std::unique_ptr<Renderer> renderer)
    {
        mRenderer = std::move(renderer);
    }

    void Viewer::realize()
    {
        Contexts contexts;
        getContexts(contexts, false);
        for (osg::GraphicsContext* context : contexts)
            context->realize();

        mRealized = true;
    }

    void Viewer::renderingTraversals()
    {
        if (_done || !mRenderer)
            return;

        const osg::Timer_t start = osg::Timer::instance()->tick();

        mRenderer->renderFrame(*this);

        osg::Stats* stats = getViewerStats();
        if (stats != nullptr && stats->collectStats("frame_rate"))
        {
            const unsigned frameNumber = getFrameStamp()->getFrameNumber();
            const double startTime = osg::Timer::instance()->delta_s(getStartTick(), start);
            const double endTime = osg::Timer::instance()->delta_s(getStartTick(), osg::Timer::instance()->tick());
            stats->setAttribute(frameNumber, "Rendering traversals begin time", startTime);
            stats->setAttribute(frameNumber, "Rendering traversals end time", endTime);
            stats->setAttribute(frameNumber, "Rendering traversals time taken", endTime - startTime);
        }
    }
}
