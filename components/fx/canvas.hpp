#ifndef OPENMW_COMPONENTS_FX_CANVAS_H
#define OPENMW_COMPONENTS_FX_CANVAS_H

#include <vector>

#include "technique.hpp"
#include "types.hpp"

namespace osg
{
    class StateSet;
}

namespace Fx
{
    class StateUpdater;

    /// The post-processing canvas's work for a frame, for renderers that run its passes themselves rather than through
    /// its OpenGL draw, such as the Metal renderer. The renderer draws the scene into its own targets, runs each
    /// unmasked technique's passes in order with the scene, its depth and normals bound as the omw_ samplers, and
    /// draws the last technique's resolving pass to the screen.
    class Canvas
    {
    public:
        virtual ~Canvas() = default;

        /// Without post-processing, or with every technique masked, the scene goes to the screen unchanged.
        virtual bool getPostProcessing() const = 0;

        virtual const DispatchArray& getPasses() const = 0;

        /// Techniques with any of these Technique::Flag_Disable_* flags are skipped this frame.
        virtual FlagsType getMask() const = 0;

        /// Whether a technique needs the scene's average luminance (omw_EyeAdaptation).
        virtual bool getCalculateAvgLum() const = 0;

        /// Whether a technique reads the scene's normals (omw_SamplerNormals).
        virtual bool getNormals() const = 0;

        /// Render targets created or resized since the last call, to clear before they are read.
        virtual std::vector<Types::RenderTarget> takeDirtyAttachments() const = 0;

        /// The omw uniform block's values.
        virtual const StateUpdater* getStateUpdater() const = 0;

        /// Uniforms shared by every pass, such as the point lights.
        virtual const osg::StateSet* getSharedStateSet() const = 0;
    };
}

#endif
