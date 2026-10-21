#include "graphicswindow.hpp"

#include <osg/State>

namespace Metal
{
    GraphicsWindow::GraphicsWindow(osg::GraphicsContext::Traits* traits)
    {
        _traits = traits;

        // Some OSG code expects every context to have a State, even though nothing is ever applied to it.
        setState(new osg::State);
        getState()->setGraphicsContext(this);
        getState()->setContextID(osg::GraphicsContext::createNewContextID());
    }

    GraphicsWindow::~GraphicsWindow()
    {
        close(true);
    }

    bool GraphicsWindow::realizeImplementation()
    {
        mRealized = true;
        return true;
    }

    void GraphicsWindow::closeImplementation()
    {
        mRealized = false;
    }
}
