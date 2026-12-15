set(NAVMESHTOOL_LIB
    worldspacedata.cpp
    navmesh.cpp
)

source_group(apps\\navmeshtool FILES ${NAVMESHTOOL_LIB} main.cpp)

add_library(openmw-navmeshtool-lib STATIC ${NAVMESHTOOL_LIB})

target_link_libraries(openmw-navmeshtool-lib
    Boost::program_options
    RecastNavigation::Recast
    components
)

if (OPENMW_IOS AND TARGET openmw)
    add_library(openmw-ios-navmesh STATIC main.cpp)
    target_compile_definitions(openmw-ios-navmesh PRIVATE OPENMW_NAVMESHTOOL_EMBEDDED)
    target_link_libraries(openmw-ios-navmesh PRIVATE openmw-navmeshtool-lib)
    target_link_libraries(openmw openmw-ios-navmesh)
endif()

if (NOT BUILD_NAVMESHTOOL)
    return()
endif()

if (ANDROID)
    add_library(openmw-navmeshtool SHARED main.cpp)
else()
    openmw_add_executable(openmw-navmeshtool main.cpp)
endif()

target_link_libraries(openmw-navmeshtool openmw-navmeshtool-lib)

if (WIN32)
    target_sources(openmw-navmeshtool PRIVATE ${CMAKE_SOURCE_DIR}/files/windows/other-apps.manifest)
endif()

if (BUILD_WITH_CODE_COVERAGE)
    target_compile_options(openmw-navmeshtool PRIVATE --coverage)
    target_link_libraries(openmw-navmeshtool gcov)
endif()

if (NOT APPLE)
    install(TARGETS openmw-navmeshtool RUNTIME_DEPENDENCY_SET openmw-dependencies)
endif()

if (MSVC AND PRECOMPILE_HEADERS_WITH_MSVC)
    target_precompile_headers(openmw-navmeshtool REUSE_FROM components)
endif()
