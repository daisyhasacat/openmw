#ifndef OPENMW_COMPONENTS_METAL_RENDERER_H
#define OPENMW_COMPONENTS_METAL_RENDERER_H

#include <cstddef>
#include <filesystem>
#include <memory>
#include <string>

#include <osg/Vec2i>

struct SDL_Window;

namespace osgViewer
{
    class Viewer;
}

namespace Metal
{
    struct SceneEnvironment;

    struct FrameStatistics
    {
        unsigned mDrawCalls = 0;
        std::size_t mTextures = 0;
        std::size_t mPipelines = 0;
        /// Seconds spent in the cull traversal.
        double mCullTime = 0;
        /// Seconds spent recording the frame on the CPU.
        double mEncodeTime = 0;
        /// Seconds the GPU spent on the last completed frame.
        double mGpuTime = 0;
    };

    /// Owns the Metal device and the window's CAMetalLayer, and draws each frame.
    class Renderer
    {
    public:
        /// shaderPath is the resources/shaders directory.
        Renderer(SDL_Window* window, const std::filesystem::path& shaderPath, bool vsync);
        ~Renderer();

        Renderer(const Renderer&) = delete;
        Renderer& operator=(const Renderer&) = delete;

        std::string getDeviceName() const;

        /// Size of the window's backbuffer in pixels.
        osg::Vec2i getDrawableSize() const;

        void setVSync(bool vsync);

        /// Lighting and fog for the next frames.
        void setSceneEnvironment(const SceneEnvironment& environment);

        void renderFrame(osgViewer::Viewer& viewer);

        FrameStatistics getFrameStatistics() const;

    private:
        struct Impl;
        std::unique_ptr<Impl> mImpl;
    };
}

#endif
