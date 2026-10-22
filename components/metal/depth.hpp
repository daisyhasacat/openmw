#ifndef OPENMW_COMPONENTS_METAL_DEPTH_H
#define OPENMW_COMPONENTS_METAL_DEPTH_H

#include <osg/Matrixd>

namespace Metal
{
    inline osg::Matrixd reverseDepthProjection(const osg::Matrixd& projection)
    {
        // Map OpenGL [-w, w] to reversed Metal [w, 0] in double precision, before narrowing to float.
        // Subtracting projected depth from w in the vertex shader would lose distant depth detail.
        const osg::Matrixd reverseDepth(1, 0, 0, 0, 0, 1, 0, 0, 0, 0, -0.5, 0, 0, 0, 0.5, 1);
        return projection * reverseDepth;
    }
}

#endif
