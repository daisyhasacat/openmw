#include "thermal.hpp"

#import <Foundation/Foundation.h>

namespace Ios
{
    ThermalLimits getThermalLimits()
    {
        // Lower the frame rate first: it saves both CPU and GPU work, and keeps the image sharp. The resolution only
        // drops once iOS says the device is hot enough that it will soon slow itself down.
        switch ([NSProcessInfo processInfo].thermalState)
        {
            case NSProcessInfoThermalStateNominal:
                return { 0, 0.0f, 1.0f };
            case NSProcessInfoThermalStateFair:
                return { 1, 60.0f, 1.0f };
            case NSProcessInfoThermalStateSerious:
                return { 2, 30.0f, 0.8f };
            case NSProcessInfoThermalStateCritical:
                return { 3, 30.0f, 0.6f };
        }
        return {};
    }

    const char* getThermalStateName(int state)
    {
        static const char* const names[] = { "nominal", "fair", "serious", "critical" };
        return state >= 0 && state < 4 ? names[state] : "unknown";
    }
}
