#ifndef OPENMW_IOS_THERMAL_H
#define OPENMW_IOS_THERMAL_H

namespace Ios
{
    /// How hard the game may run at the device's current thermal state, as iOS reports it.
    struct ThermalLimits
    {
        /// 0: nominal, 1: fair, 2: serious, 3: critical.
        int mState = 0;
        /// Highest frame rate to allow, or 0 for no extra limit.
        float mFrameRateLimit = 0.0f;
        /// Fraction of the screen's resolution to render.
        float mResolutionScale = 1.0f;
    };

    ThermalLimits getThermalLimits();

    const char* getThermalStateName(int state);
}

#endif
