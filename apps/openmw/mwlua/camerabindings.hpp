#ifndef MWLUA_CAMERABINDINGS_H
#define MWLUA_CAMERABINDINGS_H

#include <sol/forward.hpp>

namespace MWLua
{
    struct Context;
    sol::table initCameraPackage(const Context& context);
}

#endif // MWLUA_CAMERABINDINGS_H
