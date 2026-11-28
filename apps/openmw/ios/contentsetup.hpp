#ifndef OPENMW_IOS_CONTENTSETUP_H
#define OPENMW_IOS_CONTENTSETUP_H

#include <functional>

namespace Ios
{
    // Presents setup asynchronously so UIKit can deliver discovery and download callbacks.
    void showContentSetup(std::function<void()> startGame);
}
#endif
