#ifndef OPENMW_COMPONENTS_METAL_BLENDFACTOR_H
#define OPENMW_COMPONENTS_METAL_BLENDFACTOR_H

#import <Metal/Metal.h>

#include <osg/BlendFunc>

namespace Metal
{
    inline MTLBlendFactor toBlendFactor(unsigned factor)
    {
        switch (factor)
        {
            case osg::BlendFunc::ZERO:
                return MTLBlendFactorZero;
            case osg::BlendFunc::ONE:
                return MTLBlendFactorOne;
            case osg::BlendFunc::SRC_COLOR:
                return MTLBlendFactorSourceColor;
            case osg::BlendFunc::ONE_MINUS_SRC_COLOR:
                return MTLBlendFactorOneMinusSourceColor;
            case osg::BlendFunc::DST_COLOR:
                return MTLBlendFactorDestinationColor;
            case osg::BlendFunc::ONE_MINUS_DST_COLOR:
                return MTLBlendFactorOneMinusDestinationColor;
            case osg::BlendFunc::SRC_ALPHA:
                return MTLBlendFactorSourceAlpha;
            case osg::BlendFunc::ONE_MINUS_SRC_ALPHA:
                return MTLBlendFactorOneMinusSourceAlpha;
            case osg::BlendFunc::DST_ALPHA:
                return MTLBlendFactorDestinationAlpha;
            case osg::BlendFunc::ONE_MINUS_DST_ALPHA:
                return MTLBlendFactorOneMinusDestinationAlpha;
            case osg::BlendFunc::SRC_ALPHA_SATURATE:
                return MTLBlendFactorSourceAlphaSaturated;
            case osg::BlendFunc::CONSTANT_COLOR:
                return MTLBlendFactorBlendColor;
            case osg::BlendFunc::ONE_MINUS_CONSTANT_COLOR:
                return MTLBlendFactorOneMinusBlendColor;
            case osg::BlendFunc::CONSTANT_ALPHA:
                return MTLBlendFactorBlendAlpha;
            case osg::BlendFunc::ONE_MINUS_CONSTANT_ALPHA:
                return MTLBlendFactorOneMinusBlendAlpha;
            default:
                return MTLBlendFactorOne;
        }
    }
}

#endif
