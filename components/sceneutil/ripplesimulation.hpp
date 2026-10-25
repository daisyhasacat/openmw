#ifndef OPENMW_COMPONENTS_SCENEUTIL_RIPPLESIMULATION_H
#define OPENMW_COMPONENTS_SCENEUTIL_RIPPLESIMULATION_H

#include <cstddef>
#include <vector>

#include <osg/Vec2f>
#include <osg/Vec3f>

namespace osg
{
    class Texture2D;
}

namespace SceneUtil
{
    /// Water ripples simulated on the GPU in two ping-pong textures. Renderers that cannot run the drawable's OpenGL
    /// passes, such as the Metal renderer, advance it from this description instead: for each unpaused frame, stamp the
    /// emitted ripples from texture 0 into texture 1, then step the wave equation from texture 1 back into texture 0,
    /// which the water shader reads.
    class RippleSimulation
    {
    public:
        struct Frame
        {
            bool mPaused = true;
            // In texels, since the previous step
            osg::Vec2f mOffset;
            // xy: position in texels, z: wave size in texels
            std::vector<osg::Vec3f> mPositions;
            double mSimulationTime = 0;
        };

        // Texture size in texels, and world units per texel
        static constexpr std::size_t sTextureSize = 1024;
        static constexpr float sWorldScale = 2.5f;

        virtual ~RippleSimulation() = default;

        /// The state prepared during the cull traversal of the given frame.
        virtual const Frame& getFrame(unsigned frameNumber) const = 0;

        virtual osg::Texture2D* getTexture(std::size_t index) const = 0;
    };
}

#endif
