#ifndef OPENMW_COMPONENTS_METAL_RENDERER_H
#define OPENMW_COMPONENTS_METAL_RENDERER_H

#include <cstddef>
#include <filesystem>
#include <functional>
#include <memory>
#include <string>

#include <osg/Vec2i>
#include <osg/Vec3f>
#include <osg/ref_ptr>

struct SDL_Window;

namespace osg
{
    class Image;
}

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

        /// Size in pixels the 3D scene is drawn at: the backbuffer's, reduced by the resolution scale.
        osg::Vec2i getSceneSize() const;

        void setVSync(bool vsync);

        /// Fraction of the backbuffer's width and height to render, stretched to fill the window. 1 renders every
        /// pixel; lower values trade sharpness for less GPU work.
        void setResolutionScale(float scale);

        /// Lighting and fog for the next frames.
        void setSceneEnvironment(const SceneEnvironment& environment);

        void renderFrame(osgViewer::Viewer& viewer);

        FrameStatistics getFrameStatistics() const;

        /// Whether no sample of the water surface was visible in the last completed frames, whether the surface was
        /// hidden or not drawn at all, so that rendering its reflection would be wasted.
        bool isWaterOccluded() const;

        /// Receives a presented frame as an RGB image in OpenGL row order (bottom row first). Called on a Metal
        /// completion thread.
        using CaptureCallback = std::function<void(osg::ref_ptr<osg::Image> image)>;

        /// Captures the next frame that can be read back and passes it to callback. Without includeGui, the image
        /// holds the 3D scene before the GUI is drawn over it, as for saved game screenshots.
        void requestCapture(CaptureCallback callback, bool includeGui = true);

        /// Draws an image over the 3D scene and under the GUI, stretched over the screen, from the next frame on:
        /// BGRA, 8 bits per channel, colour premultiplied by alpha, top row first. The pixels are copied. With
        /// pixels null, no image is drawn. With subject, the image is at that world position's depth, and the
        /// scene hides it where it is nearer.
        void setOverlay(const void* pixels, unsigned width, unsigned height, std::size_t bytesPerRow,
            const osg::Vec3f* subject = nullptr);

    private:
        struct Impl;
        std::unique_ptr<Impl> mImpl;
    };
}

#endif
