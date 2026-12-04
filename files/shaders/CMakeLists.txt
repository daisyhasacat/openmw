if (NOT DEFINED OPENMW_RESOURCES_ROOT)
    return()
endif()

# Copy resource files into the build directory
set(SDIR ${CMAKE_CURRENT_SOURCE_DIR})
set(DDIRRELATIVE resources/shaders)

set(SHADER_FILES
    lib/water/fresnel.glsl
    lib/water/rain_ripples.glsl
    lib/water/ripples.glsl
    lib/view/depth.glsl
    lib/luminance/constants.glsl
    lib/particle/soft.glsl
    lib/particle/occlusion.glsl
    lib/util/quickstep.glsl
    lib/util/coordinates.glsl
    lib/util/distortion.glsl
    lib/core/fragment.glsl
    lib/core/fragment.h.glsl
    lib/core/fragment_multiview.glsl
    lib/core/lighting_fragment.glsl
    lib/core/lighting_vertex.glsl
    lib/core/lighting_fragment_legacy.glsl
    lib/core/lighting_vertex_legacy.glsl
    lib/core/lighting_fragment_impl.glsl
    lib/core/lighting_vertex_impl.glsl
    lib/core/vertex.glsl
    lib/core/vertex.h.glsl
    lib/core/vertex_multiview.glsl
    lib/light/bindings.glsl
    lib/light/bindings-legacy.glsl
    lib/light/clamp.glsl
    lib/light/util.glsl
    lib/light/struct.glsl
    lib/sky/passes.glsl
    lib/material/parallax.glsl
    lib/material/alpha.glsl
    lib/material/struct.glsl
    lib/material/vertexcolors.glsl
    lib/material/colormodes.glsl
    compatibility/ripples_blobber.frag
    compatibility/ripples_simulate.frag
    compatibility/fog.glsl
    compatibility/groundcover.vert
    compatibility/groundcover.frag
    compatibility/globalmap.vert
    compatibility/globalmap.frag
    compatibility/water.vert
    compatibility/water.frag
    compatibility/objects.vert
    compatibility/objects.frag
    compatibility/terrain.vert
    compatibility/terrain.frag
    compatibility/terrain_composite.vert
    compatibility/terrain_composite.frag
    compatibility/shadows_vertex.glsl
    compatibility/shadows_fragment.glsl
    compatibility/shadowcasting.vert
    compatibility/shadowcasting.frag
    compatibility/normals.glsl
    compatibility/multiview_resolve.vert
    compatibility/multiview_resolve.frag
    compatibility/outline.frag
    compatibility/outline.vert
    compatibility/depthclipped.vert
    compatibility/depthclipped.frag
    compatibility/gui.vert
    compatibility/gui.frag
    compatibility/logo.vert
    compatibility/logo.frag
    compatibility/debug.vert
    compatibility/debug.frag
    compatibility/sky.vert
    compatibility/sky.frag
    compatibility/fullscreen_tri.vert
    compatibility/fullscreen_tri.frag
    compatibility/bs/default.vert
    compatibility/bs/default.frag
    compatibility/bs/nolighting.vert
    compatibility/bs/nolighting.frag
    compatibility/luminance/resolve.frag
    compatibility/luminance/luminance.frag
    core/ripples_blobber.comp
    core/ripples_simulate.comp
    core/gui.frag
    core/gui.vert
    core/lighting/cluster.comp
    core/lighting/cull.comp
)

copy_all_resource_files(${CMAKE_CURRENT_SOURCE_DIR} ${OPENMW_RESOURCES_ROOT} ${DDIRRELATIVE} "${SHADER_FILES}")

# On Apple, each app bundle adds this directory for its own resources. Only the game renders with Metal, and its
# bundle is the first to add it.
if (OPENMW_RENDERER_METAL AND NOT TARGET metal-shaders)
    # Precompile the Metal shaders into one library that the renderer loads at startup.
    # These are host tools; select the shader target explicitly for cross-compilation.
    execute_process(COMMAND xcrun -sdk macosx --find metal
        OUTPUT_VARIABLE METAL_COMPILER OUTPUT_STRIP_TRAILING_WHITESPACE)
    execute_process(COMMAND xcrun -sdk macosx --find metallib
        OUTPUT_VARIABLE METAL_LINKER OUTPUT_STRIP_TRAILING_WHITESPACE)
    execute_process(COMMAND "${METAL_COMPILER}" --version
        RESULT_VARIABLE METAL_COMPILER_RESULT OUTPUT_QUIET ERROR_QUIET)
    if (NOT METAL_COMPILER_RESULT EQUAL 0)
        message(FATAL_ERROR "The Metal shader compiler is missing. Install it with: xcodebuild -downloadComponent MetalToolchain")
    endif()

    set(METAL_SHADER_SOURCES metal/world.metal metal/gui.metal metal/water.metal metal/ripples.metal
        metal/postprocess.metal)
    set(METAL_SHADER_HEADERS ${CMAKE_CURRENT_SOURCE_DIR}/metal/shaderinterface.h)
    set(METAL_COMPILE_FLAGS -std=metal3.0 -Wall -Werror)
    if(NOT OPENMW_IOS)
        execute_process(COMMAND xcrun -sdk macosx --show-sdk-path
            OUTPUT_VARIABLE METAL_SYSROOT OUTPUT_STRIP_TRAILING_WHITESPACE)
        list(APPEND METAL_COMPILE_FLAGS -isysroot ${METAL_SYSROOT})
    endif()
    if (CMAKE_OSX_DEPLOYMENT_TARGET)
        if(OPENMW_IOS)
            set(METAL_TARGET "air64-apple-ios${CMAKE_OSX_DEPLOYMENT_TARGET}")
            if(CMAKE_OSX_SYSROOT MATCHES "iphonesimulator")
                string(APPEND METAL_TARGET "-simulator")
            endif()
            list(APPEND METAL_COMPILE_FLAGS -target ${METAL_TARGET} -isysroot ${CMAKE_OSX_SYSROOT})
        else()
            list(APPEND METAL_COMPILE_FLAGS -mmacos-version-min=${CMAKE_OSX_DEPLOYMENT_TARGET})
        endif()
    endif()
    # Keep source and line information for Xcode's shader debugger outside release builds.
    set(METAL_DEBUG_FLAGS $<$<CONFIG:Debug,RelWithDebInfo>:-gline-tables-only$<SEMICOLON>-frecord-sources>)

    set(METAL_AIR_FILES)
    foreach (source ${METAL_SHADER_SOURCES})
        get_filename_component(name ${source} NAME_WE)
        set(air ${CMAKE_CURRENT_BINARY_DIR}/metal/${name}.air)
        add_custom_command(OUTPUT ${air}
            COMMAND ${CMAKE_COMMAND} -E make_directory ${CMAKE_CURRENT_BINARY_DIR}/metal
            COMMAND "${METAL_COMPILER}" ${METAL_COMPILE_FLAGS} ${METAL_DEBUG_FLAGS}
                -c ${CMAKE_CURRENT_SOURCE_DIR}/${source} -o ${air}
            DEPENDS ${CMAKE_CURRENT_SOURCE_DIR}/${source} ${METAL_SHADER_HEADERS}
            COMMENT "Compiling Metal shader ${source}"
            COMMAND_EXPAND_LISTS
            VERBATIM)
        list(APPEND METAL_AIR_FILES ${air})
    endforeach()

    get_generator_is_multi_config(multi_config)
    if (multi_config)
        set(METAL_LIBRARY_DIRS)
        foreach (cfgtype ${CMAKE_CONFIGURATION_TYPES})
            list(APPEND METAL_LIBRARY_DIRS ${OPENMW_RESOURCES_ROOT}/${cfgtype}/${DDIRRELATIVE}/metal)
        endforeach()
    else()
        set(METAL_LIBRARY_DIRS ${OPENMW_RESOURCES_ROOT}/${DDIRRELATIVE}/metal)
    endif()

    set(METAL_LIBRARIES)
    foreach (dir ${METAL_LIBRARY_DIRS})
        add_custom_command(OUTPUT ${dir}/openmw.metallib
            COMMAND ${CMAKE_COMMAND} -E make_directory ${dir}
            COMMAND "${METAL_LINKER}" ${METAL_AIR_FILES} -o ${dir}/openmw.metallib
            DEPENDS ${METAL_AIR_FILES}
            COMMENT "Linking Metal shader library ${dir}/openmw.metallib"
            VERBATIM)
        list(APPEND METAL_LIBRARIES ${dir}/openmw.metallib)
    endforeach()
    add_custom_target(metal-shaders ALL DEPENDS ${METAL_LIBRARIES})
endif()
