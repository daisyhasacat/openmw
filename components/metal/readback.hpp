#ifndef OPENMW_COMPONENTS_METAL_READBACK_H
#define OPENMW_COMPONENTS_METAL_READBACK_H

#include <optional>

#include <osg/Viewport>

namespace Metal
{
    struct ReadbackRegion
    {
        unsigned mX;
        unsigned mY;
        unsigned mWidth;
        unsigned mHeight;
    };

    /// Image attachments receive the viewport rectangle, not the entire texture attachment.
    inline std::optional<ReadbackRegion> getReadbackRegion(
        unsigned textureWidth, unsigned textureHeight, const osg::Viewport* viewport)
    {
        if (viewport == nullptr)
            return ReadbackRegion{ 0, 0, textureWidth, textureHeight };
        if (viewport->x() < 0 || viewport->y() < 0 || viewport->width() <= 0 || viewport->height() <= 0
            || viewport->x() + viewport->width() > textureWidth
            || viewport->y() + viewport->height() > textureHeight)
            return std::nullopt;
        return ReadbackRegion{ static_cast<unsigned>(viewport->x()), static_cast<unsigned>(viewport->y()),
            static_cast<unsigned>(viewport->width()), static_cast<unsigned>(viewport->height()) };
    }
}

#endif
