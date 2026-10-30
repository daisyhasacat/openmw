if(CMAKE_VERSION VERSION_LESS 3.21)
    message(FATAL_ERROR "iOS builds require CMake 3.21 or newer")
endif()

if(NOT CMAKE_OSX_DEPLOYMENT_TARGET)
    set(CMAKE_OSX_DEPLOYMENT_TARGET "17.0" CACHE STRING "Minimum supported iOS version" FORCE)
elseif(CMAKE_OSX_DEPLOYMENT_TARGET VERSION_LESS 17.0)
    message(FATAL_ERROR "The iOS Metal build requires iOS 17.0 or newer")
endif()

# Desktop tools and Qt cannot be linked into an iOS application. Explicitly enabling one is an error.
foreach(tool LAUNCHER WIZARD OPENCS MWINIIMPORTER ESSIMPORTER BSATOOL ESMTOOL NIFTEST
        NAVMESHTOOL BULLETOBJECTTOOL COMPONENTS_TESTS OPENCS_TESTS OPENMW_TESTS BENCHMARKS)
    option(BUILD_${tool} "Build ${tool}" OFF)
    if(BUILD_${tool})
        message(FATAL_ERROR "BUILD_${tool} is not supported for iOS; build desktop tools separately")
    endif()
endforeach()
set(OSG_STATIC ON CACHE BOOL "Use static OSG on iOS")
set(MYGUI_STATIC ON CACHE BOOL "Use static MyGUI on iOS")

set(OPENMW_IOS_BUNDLE_ID "org.openmw.OpenMW" CACHE STRING "iOS app bundle identifier")
