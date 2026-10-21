#ifndef OPENMW_COMPONENTS_METAL_VIEWER_H
#define OPENMW_COMPONENTS_METAL_VIEWER_H

#include <memory>

#include <osgViewer/Viewer>

namespace Metal
{
    class Renderer;

    /// An osgViewer::Viewer whose frames are drawn by the Metal renderer. Event and update traversals are unchanged,
    /// so the scene graph keeps driving game state; the OpenGL cull and draw traversals never run, and no OpenGL
    /// context or graphics thread is created.
    class Viewer final : public osgViewer::Viewer
    {
    public:
        Viewer();

        void setRenderer(std::unique_ptr<Renderer> renderer);
        Renderer* getRenderer() const { return mRenderer.get(); }

        bool isRealized() const override { return mRealized; }
        void realize() override;

        void renderingTraversals() override;

        void startThreading() override {}
        void stopThreading() override {}

    private:
        ~Viewer() override;

        std::unique_ptr<Renderer> mRenderer;
        bool mRealized = false;
    };
}

#endif
