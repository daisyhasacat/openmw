#ifndef OPENMW_COMPONENTS_METAL_GRAPHICSWINDOW_H
#define OPENMW_COMPONENTS_METAL_GRAPHICSWINDOW_H

#include <osgViewer/GraphicsWindow>

namespace Metal
{
    /// Stands in for the SDL window on the viewer's camera. It carries the window traits and forwards resize events
    /// to OSG, but owns no OpenGL context: the Metal renderer presents to the window itself.
    class GraphicsWindow final : public osgViewer::GraphicsWindow
    {
    public:
        explicit GraphicsWindow(osg::GraphicsContext::Traits* traits);

        bool isSameKindAs(const Object* object) const override
        {
            return dynamic_cast<const GraphicsWindow*>(object) != nullptr;
        }
        const char* libraryName() const override { return "openmw"; }
        const char* className() const override { return "MetalGraphicsWindow"; }

        bool valid() const override { return true; }

        bool realizeImplementation() override;
        bool isRealizedImplementation() const override { return mRealized; }
        void closeImplementation() override;
        // There is no OpenGL context to make current. Failing here also keeps OSG from issuing OpenGL calls, which
        // would crash, when it closes the window.
        bool makeCurrentImplementation() override { return false; }
        bool releaseContextImplementation() override { return true; }
        void swapBuffersImplementation() override {}

    private:
        ~GraphicsWindow() override;

        bool mRealized = false;
    };
}

#endif
