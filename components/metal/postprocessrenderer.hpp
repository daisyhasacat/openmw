#ifndef OPENMW_COMPONENTS_METAL_POSTPROCESSRENDERER_H
#define OPENMW_COMPONENTS_METAL_POSTPROCESSRENDERER_H

#import <Metal/Metal.h>

#include <memory>

namespace Fx
{
    class Canvas;
}

namespace Metal
{
    class TextureCache;

    /// Runs the post-processing canvas's techniques with Metal. Their GLSL passes are translated to MSL at runtime,
    /// since techniques come from users, and run in the order PingPongCanvas's OpenGL draw would run them.
    class PostProcessRenderer
    {
    public:
        static constexpr MTLPixelFormat sNormalsFormat = MTLPixelFormatRGBA16Float;

        PostProcessRenderer(id<MTLDevice> device, id<MTLLibrary> library, MTLPixelFormat sceneFormat);
        ~PostProcessRenderer();

        /// Whether the canvas has techniques to run this frame. The scene then renders into getSceneColor, and
        /// getSceneNormals when the canvas reads normals, rather than onto the screen.
        static bool isActive(const Fx::Canvas* canvas);

        id<MTLTexture> getSceneColor(unsigned width, unsigned height);
        id<MTLTexture> getSceneNormals(unsigned width, unsigned height);

        /// Runs the techniques on the scene drawn this frame, and draws the result onto screen. sceneDepth holds the
        /// scene's reversed depth.
        void render(const Fx::Canvas& canvas, id<MTLCommandBuffer> commandBuffer, id<MTLTexture> sceneDepth,
            id<MTLTexture> screen, double frameDuration, TextureCache& textures);

    private:
        struct Impl;
        std::unique_ptr<Impl> mImpl;
    };
}

#endif
