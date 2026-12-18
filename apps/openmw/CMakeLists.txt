set(OPENMW_SOURCES
    bridge.cpp
    engine.cpp
    options.cpp
)

set(OPENMW_RESOURCES
    ${CMAKE_SOURCE_DIR}/files/windows/openmw.rc
    ${CMAKE_SOURCE_DIR}/files/windows/openmw.exe.manifest
)

set(OPENMW_HEADERS
    bridge.hpp
    doc.hpp
    engine.hpp
    options.hpp
    profile.hpp
)

if (OPENMW_RENDERER_METAL)
    list(APPEND OPENMW_SOURCES statsoverlay.cpp)
    list(APPEND OPENMW_HEADERS statsoverlay.hpp)
endif()

source_group(apps/openmw FILES main.cpp androidmain.cpp ${OPENMW_SOURCES} ${OPENMW_HEADERS} ${OPENMW_RESOURCES})

add_openmw_dir (mwrender
    actors objects renderingmanager animation rotatecontroller sky skyutil npcanimation esm4npcanimation vismask
    creatureanimation effectmanager util renderinginterface pathgrid rendermode weaponanimation screenshotmanager
    bulletdebugdraw globalmap characterpreview camera localmap water portal terrainstorage ripplesimulation
    renderbin actoranimation landmanager navmesh actorspaths recastmesh fogmanager objectpaging groundcover
    postprocessor pingpongcull luminancecalculator pingpongcanvas transparentpass opaqueblit waterawaretransparentbin precipitationocclusion ripples
    actorutil distortion animationpriority bonegroup blendmask animblendcontroller texturereport
    )

add_openmw_dir (mwinput
    actions actionmanager bindingsmanager controllermanager controlswitch
    inputmanagerimp mousemanager keyboardmanager sensormanager gyromanager
    )

add_openmw_dir (mwgui
    layout textinput widgets race class birth review windowmanagerimp console dialogue
    windowbase statswindow messagebox journalwindow charactercreation
    mapwindow windowpinnablebase tooltips scrollwindow bookwindow resourceskin
    formatting inventorywindow container hud countdialog tradewindow settingswindow
    confirmationdialog alchemywindow referenceinterface spellwindow mainmenu quickkeysmenu
    itemselection spellbuyingwindow loadingscreen levelupdialog waitdialog spellcreationdialog
    enchantingdialog trainingwindow travelwindow exposedwindow cursor spellicons
    merchantrepair repair soulgemdialog companionwindow bookpage journalviewmodel journalbooks
    itemmodel containeritemmodel inventoryitemmodel sortfilteritemmodel itemview
    tradeitemmodel companionitemmodel pickpocketitemmodel controllers savegamedialog
    recharge mode videowidget backgroundimage itemwidget screenfader debugwindow spellmodel spellview
    draganddrop timeadvancer jailscreen itemchargeview keyboardnavigation textcolours statswatcher
    postprocessorhud settings worlditemmodel itemtransfer controllerbuttonsoverlay inventorytabsoverlay
    )

add_openmw_dir (mwdialogue
    dialoguemanagerimp journalimp journalentry quest topic filter selectwrapper keywordsearch scripttest
    )

add_openmw_dir (mwscript
    locals scriptmanagerimp compilercontext interpretercontext cellextensions miscextensions
    guiextensions soundextensions skyextensions statsextensions containerextensions
    aiextensions controlextensions extensions globalscripts ref dialogueextensions
    animationextensions transformationextensions consoleextensions userextensions
    )

add_openmw_dir (mwlua
    dynamicrecords objectcache luamanagerimp object objectlists userdataserializer luaevents engineevents objectvariant loadscripts contentbindings
    context menuscripts globalscripts localscripts playerscripts luabindings objectbindings cellbindings coremwscriptbindings
    mwscriptbindings camerabindings vfsbindings uibindings soundbindings inputbindings nearbybindings dialoguebindings
    postprocessingbindings stats recordstore debugbindings corebindings worldbindings worker landbindings magicbindings factionbindings
    classbindings itemdata inputprocessor animationbindings birthsignbindings racebindings markupbindings weatherbindings regionbindings
    types/types types/door types/item types/actor types/container types/lockable types/weapon types/npc types/bodypart
    types/creature types/player types/activator types/book types/lockpick types/probe types/apparatus
    types/potion types/ingredient types/misc types/repair types/armor types/light types/static
    types/clothing types/levelledlist types/terminal magictypebindings
    )

add_openmw_dir (mwsound
    soundmanagerimp openaloutput ffmpegdecoder headcache warmqueue sound soundbuffer sounddecoder soundoutput
    loudness movieaudiofactory alext efx efxpresets regionsoundselector watersoundupdater
    )

add_openmw_dir (mwworld
    refdata worldimp scene globals class action nullaction actionteleport
    containerstore actiontalk actiontake manualref player cellvisitors failedaction
    worldmodel localscripts customdata inventorystore ptr actionopen actionread actionharvest
    actionequip timestamp actionalchemy cellstore actionapply actioneat
    store esmstore fallback actionrepair actionsoulgem livecellref actiondoor
    contentloader esmloader actiontrap cellreflist cellref weather projectilemanager
    cellpreloader datetimemanager groundcoverstore magiceffects cell ptrregistry
    positioncellgrid
    )

add_openmw_dir (mwphysics
    physicssystem trace collisiontype actor convert object heightfield closestnotmerayresultcallback
    contacttestresultcallback stepper movementsolver projectile
    actorconvexcallback raycasting mtphysics contacttestwrapper projectileconvexcallback
    )

add_openmw_dir (mwclass
    classes activator creature npc weapon armor potion apparatus book clothing container door
    ingredient creaturelevlist itemlevlist light lockpick misc probe repair static actor bodypart
    esm4base esm4npc door4 light4
    )

add_openmw_dir (mwmechanics
    mechanicsmanagerimp stat creaturestats magiceffects movement movingtarget actorutil spelllist
    drawstate spells activespells npcstats aipackage aisequence aipursue alchemy aiwander aitravel aifollow aiavoiddoor aibreathe
    aicast aiescort aiface aiactivate aicombat recharge repair enchanting pathfinding pathgrid security spellcasting spellresistance
    disease pickpocket levelledlist combat steering obstacle autocalcspell difficultyscaling aicombataction summoning
    character actors objects aistate weaponpriority spellpriority weapontype spellutil
    spelleffects
    )

add_openmw_dir (mwstate
    statemanagerimp charactermanager character quicksavemanager
    )

add_openmw_dir (mwbase
    environment world scriptmanager dialoguemanager journal soundmanager mechanicsmanager
    inputmanager windowmanager statemanager luamanager
    )

# Main executable

add_library(openmw-lib STATIC
    ${OPENMW_FILES}
    ${OPENMW_SOURCES}
)

if (MSVC)
    # these TUs take a lot of memory for codegen
    # in CI, they often go over the 8GB memory limit if another cl.exe is running at the same time
    # this option (make sure you're not looking at the docs for the identically-named linker option) stops four codegen threads being spun off
    # it hurts build time ~33% to enable this unnecessarily, though, so target it to the hungriest boys
    set_source_files_properties(
        mwlua/dialoguebindings.cpp
        mwlua/magicbindings.cpp
        mwlua/objectbindings
        mwlua/stats.cpp
        mwworld/esmstore.cpp
        PROPERTIES
        COMPILE_OPTIONS /cgthreads1
    )
endif()

if(BUILD_OPENMW)
    if (ANDROID)
        add_library(openmw SHARED
            main.cpp
            androidmain.cpp
        )
    elseif(OPENMW_IOS)
        if(CMAKE_OSX_SYSROOT MATCHES "iphonesimulator")
            set(OPENMW_IOS_BUNDLE_PLATFORM "iPhoneSimulator")
        else()
            set(OPENMW_IOS_BUNDLE_PLATFORM "iPhoneOS")
        endif()
        add_executable(openmw MACOSX_BUNDLE main.cpp ios/contentsetup.mm ios/thermal.mm ios/touchgamepad.mm ios/window.mm)
        set_source_files_properties(ios/contentsetup.mm ios/thermal.mm ios/touchgamepad.mm ios/window.mm PROPERTIES COMPILE_FLAGS "-fobjc-arc")
        set_target_properties(openmw PROPERTIES
            MACOSX_BUNDLE_INFO_PLIST "${OpenMW_SOURCE_DIR}/files/ios/Info.plist.in"
            MACOSX_BUNDLE_GUI_IDENTIFIER "${OPENMW_IOS_BUNDLE_ID}"
            XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER "${OPENMW_IOS_BUNDLE_ID}"
            XCODE_ATTRIBUTE_TARGETED_DEVICE_FAMILY "1,2"
            XCODE_ATTRIBUTE_SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD "YES"
            XCODE_ATTRIBUTE_CODE_SIGN_ENTITLEMENTS "${OpenMW_SOURCE_DIR}/files/ios/openmw.entitlements"
        )
        target_link_libraries(openmw SDL2::SDL2main "-framework UIKit" "-framework GameController" compression)

        # The SwiftUI launcher (apps/launcher/macos) runs inside the app and starts the engine in-process; the pages
        # that need other executables or desktop windows stay macOS-only.
        if(CMAKE_OSX_SYSROOT MATCHES "iphonesimulator")
            set(CMAKE_Swift_COMPILER_TARGET "arm64-apple-ios${CMAKE_OSX_DEPLOYMENT_TARGET}-simulator")
        else()
            set(CMAKE_Swift_COMPILER_TARGET "arm64-apple-ios${CMAKE_OSX_DEPLOYMENT_TARGET}")
        endif()
        enable_language(Swift)
        set(OPENMW_LAUNCHER_DIR "${OpenMW_SOURCE_DIR}/apps/launcher/macos")
        add_library(openmw-launcher-core STATIC "${OPENMW_LAUNCHER_DIR}/core/launchercore.cpp")
        target_link_libraries(openmw-launcher-core PRIVATE components SDL2::SDL2 OpenAL::OpenAL)
        add_library(openmw-ios-launcher STATIC
            "${OPENMW_LAUNCHER_DIR}/Sources/Core.swift"
            "${OPENMW_LAUNCHER_DIR}/Sources/GameSettings.swift"
            "${OPENMW_LAUNCHER_DIR}/Sources/LauncherSettings.swift"
            "${OPENMW_LAUNCHER_DIR}/Sources/ContentModel.swift"
            "${OPENMW_LAUNCHER_DIR}/Sources/Launcher.swift"
            "${OPENMW_LAUNCHER_DIR}/Sources/DataFilesModel.swift"
            "${OPENMW_LAUNCHER_DIR}/Sources/SettingsModel.swift"
            "${OPENMW_LAUNCHER_DIR}/Sources/DataFilesView.swift"
            "${OPENMW_LAUNCHER_DIR}/Sources/SettingsView.swift"
            "${OPENMW_LAUNCHER_DIR}/Sources/IOSLauncher.swift"
        )
        # The project's compiler warnings and definitions are for C and C++, which swiftc does not accept.
        set_target_properties(openmw-ios-launcher PROPERTIES
            COMPILE_OPTIONS ""
            COMPILE_DEFINITIONS ""
            INCLUDE_DIRECTORIES ""
            Swift_LANGUAGE_VERSION 5
        )
        target_compile_options(openmw-ios-launcher PRIVATE
            -import-objc-header "${CMAKE_CURRENT_SOURCE_DIR}/ios/launcherbridge.h")
        target_link_libraries(openmw openmw-ios-launcher openmw-launcher-core)
        # Link with the C++ toolchain, which accepts the project's flags; the Swift objects then need the Swift runtime's
        # libraries (in the OS) and the toolchain's compatibility libraries found explicitly.
        set_target_properties(openmw PROPERTIES LINKER_LANGUAGE CXX)
        if(CMAKE_OSX_SYSROOT MATCHES "iphonesimulator")
            set(OPENMW_IOS_SWIFT_PLATFORM "iphonesimulator")
        else()
            set(OPENMW_IOS_SWIFT_PLATFORM "iphoneos")
        endif()
        execute_process(COMMAND xcrun --sdk ${OPENMW_IOS_SWIFT_PLATFORM} --show-sdk-path
            OUTPUT_VARIABLE OPENMW_IOS_SDK_PATH OUTPUT_STRIP_TRAILING_WHITESPACE)
        execute_process(COMMAND xcrun --sdk ${OPENMW_IOS_SWIFT_PLATFORM} --find swiftc
            OUTPUT_VARIABLE OPENMW_IOS_SWIFTC OUTPUT_STRIP_TRAILING_WHITESPACE)
        get_filename_component(OPENMW_IOS_SWIFT_TOOLCHAIN "${OPENMW_IOS_SWIFTC}" DIRECTORY)
        target_link_options(openmw PRIVATE
            "-L${OPENMW_IOS_SDK_PATH}/usr/lib/swift"
            "-L${OPENMW_IOS_SWIFT_TOOLCHAIN}/../lib/swift/${OPENMW_IOS_SWIFT_PLATFORM}"
            "LINKER:-rpath,/usr/lib/swift")
        target_link_options(openmw PRIVATE "LINKER:-headerpad_max_install_names")
        # Compile the app icon into Assets.car; Info.plist.in declares the matching CFBundleIcons.
        if(CMAKE_OSX_SYSROOT MATCHES "iphonesimulator")
            set(OPENMW_IOS_ACTOOL_PLATFORM "iphonesimulator")
        else()
            set(OPENMW_IOS_ACTOOL_PLATFORM "iphoneos")
        endif()
        add_custom_command(TARGET openmw POST_BUILD
            COMMAND xcrun actool --compile "$<TARGET_BUNDLE_DIR:openmw>"
                --platform ${OPENMW_IOS_ACTOOL_PLATFORM}
                --minimum-deployment-target ${CMAKE_OSX_DEPLOYMENT_TARGET}
                --app-icon AppIcon --target-device iphone --target-device ipad
                --output-partial-info-plist "${CMAKE_CURRENT_BINARY_DIR}/ios-assets-info.plist"
                --output-format human-readable-text --errors --warnings
                "${OpenMW_SOURCE_DIR}/files/ios/Assets.xcassets"
            VERBATIM)
        set_target_properties(openmw PROPERTIES BUILD_WITH_INSTALL_RPATH ON
            INSTALL_RPATH "@executable_path/Frameworks")
    else()
        openmw_add_executable(openmw
            ${APPLE_BUNDLE_RESOURCES}
            ${OPENMW_RESOURCES}
            main.cpp
        )
    endif()

    target_link_libraries(openmw openmw-lib)

    # Workaround necessary to ensure osgAnimation::MatrixLinearSampler dynamic casts work under Clang
    # NOTE: it's unclear whether the broken behavior is spec-compliant
    if (CMAKE_CXX_COMPILER_ID STREQUAL Clang)
        set_target_properties(openmw PROPERTIES ENABLE_EXPORTS ON)
    endif()
endif()

# Sound stuff - here so CMake doesn't stupidly recompile EVERYTHING
# when we change the backend.
include_directories(
    ${FFmpeg_INCLUDE_DIRS}
)

target_link_libraries(openmw-lib
    # CMake's built-in OSG finder does not use pkgconfig, so we have to
    # manually ensure the order is correct for inter-library dependencies.
    # This only makes a difference with `-DOPENMW_USE_SYSTEM_OSG=ON -DOSG_STATIC=ON`.
    # https://gitlab.kitware.com/cmake/cmake/-/issues/21701
    ${OSGPARTICLE_LIBRARIES}
    ${OSGVIEWER_LIBRARIES}
    ${OSGGA_LIBRARIES}
    ${OSGSHADOW_LIBRARIES}
    ${OSGDB_LIBRARIES}
    ${OSGUTIL_LIBRARIES}
    ${OSG_LIBRARIES}
    Boost::program_options
    OpenAL::OpenAL
    ${FFmpeg_LIBRARIES}
    ${MyGUI_LIBRARIES}
    SDL2::SDL2
    ${RecastNavigation_LIBRARIES}
    osg-ffmpeg-videoplayer
    oics
    components
)

# Cloud saves through SaveSpace (see docs/savespace.md): a Rust static library built with cargo.
option(OPENMW_USE_SAVESPACE "Sync saved games with a SaveSpace server" OFF)
if (OPENMW_USE_SAVESPACE)
    set(SAVESPACE_ROOT "" CACHE PATH "SaveSpace source checkout (the directory with its Cargo.toml)")
    if (NOT EXISTS "${SAVESPACE_ROOT}/crates/savespace-ffi/include/savespace.h")
        message(FATAL_ERROR "OPENMW_USE_SAVESPACE needs SAVESPACE_ROOT set to a SaveSpace checkout")
    endif()
    if (OPENMW_IOS)
        # Homebrew's Rust has no iOS standard library; prefer rustup's cargo, which has the target added.
        find_program(CARGO_EXECUTABLE cargo HINTS "$ENV{CARGO_HOME}/bin" "$ENV{HOME}/.cargo/bin" NO_CMAKE_FIND_ROOT_PATH
            REQUIRED)
    else()
        find_program(CARGO_EXECUTABLE cargo REQUIRED)
    endif()

    set(SAVESPACE_TARGET_DIR "${CMAKE_BINARY_DIR}/savespace")
    set(SAVESPACE_CARGO_ARGS build --release --locked -p savespace-ffi
        --manifest-path "${SAVESPACE_ROOT}/Cargo.toml" --target-dir "${SAVESPACE_TARGET_DIR}")
    if (OPENMW_IOS)
        # Needs the iOS standard library: `rustup target add aarch64-apple-ios`.
        list(APPEND SAVESPACE_CARGO_ARGS --target aarch64-apple-ios)
        set(SAVESPACE_LIB_DIR "${SAVESPACE_TARGET_DIR}/aarch64-apple-ios/release")
        set(SAVESPACE_ENV IPHONEOS_DEPLOYMENT_TARGET=${CMAKE_OSX_DEPLOYMENT_TARGET})
    else()
        set(SAVESPACE_LIB_DIR "${SAVESPACE_TARGET_DIR}/release")
        if (APPLE)
            # Match the C++ code's deployment target, which without CMAKE_OSX_DEPLOYMENT_TARGET is the running macOS.
            set(SAVESPACE_MACOS_TARGET "${CMAKE_OSX_DEPLOYMENT_TARGET}")
            if (NOT SAVESPACE_MACOS_TARGET)
                execute_process(COMMAND sw_vers -productVersion
                    OUTPUT_VARIABLE SAVESPACE_MACOS_TARGET OUTPUT_STRIP_TRAILING_WHITESPACE)
            endif()
            set(SAVESPACE_ENV MACOSX_DEPLOYMENT_TARGET=${SAVESPACE_MACOS_TARGET})
        endif()
    endif()
    set(SAVESPACE_LIB "${SAVESPACE_LIB_DIR}/${CMAKE_STATIC_LIBRARY_PREFIX}savespace${CMAKE_STATIC_LIBRARY_SUFFIX}")

    # Always runs; cargo itself decides whether anything needs rebuilding.
    add_custom_target(savespace-cargo
        COMMAND ${CMAKE_COMMAND} -E env ${SAVESPACE_ENV} "${CARGO_EXECUTABLE}" ${SAVESPACE_CARGO_ARGS}
        BYPRODUCTS "${SAVESPACE_LIB}"
        COMMENT "Building SaveSpace with cargo"
        USES_TERMINAL VERBATIM)

    add_library(savespace STATIC IMPORTED GLOBAL)
    set_target_properties(savespace PROPERTIES
        IMPORTED_LOCATION "${SAVESPACE_LIB}"
        INTERFACE_INCLUDE_DIRECTORIES "${SAVESPACE_ROOT}/crates/savespace-ffi/include")
    if (APPLE)
        set_property(TARGET savespace PROPERTY INTERFACE_LINK_LIBRARIES "-framework Security" "-framework CoreFoundation")
    elseif (WIN32)
        set_property(TARGET savespace PROPERTY INTERFACE_LINK_LIBRARIES ws2_32 userenv bcrypt ntdll crypt32 secur32 ncrypt)
    else()
        set_property(TARGET savespace PROPERTY INTERFACE_LINK_LIBRARIES Threads::Threads ${CMAKE_DL_LIBS} m)
    endif()

    add_dependencies(openmw-lib savespace-cargo)
    target_link_libraries(openmw-lib savespace)
    target_compile_definitions(openmw-lib PUBLIC OPENMW_USE_SAVESPACE)

    # The iOS launcher's Cloud Saves page, where the device logs in (there is no command line on iOS).
    if (TARGET openmw-ios-launcher)
        target_sources(openmw-ios-launcher PRIVATE "${OPENMW_LAUNCHER_DIR}/Sources/CloudSavesView.swift")
        target_compile_options(openmw-ios-launcher PRIVATE -DOPENMW_USE_SAVESPACE
            "SHELL:-Xcc -DOPENMW_USE_SAVESPACE" "SHELL:-Xcc -I${SAVESPACE_ROOT}/crates/savespace-ffi/include")
    endif()
endif()

if (MSVC AND PRECOMPILE_HEADERS_WITH_MSVC)
    target_precompile_headers(openmw-lib PRIVATE
        <boost/program_options/options_description.hpp>

        <sol/sol.hpp>

        <osg/StateSet>
        <osg/Node>
        <osg/Drawable>
        <osg/Camera>

        <osgViewer/Viewer>

        <MyGUI_Widget.h>

        <algorithm>
        <filesystem>
        <fstream>
        <functional>
        <memory>
        <string>
        <string_view>
        <vector>
    )
endif()

if (ANDROID)
    target_link_libraries(openmw-lib EGL android log z)
endif (ANDROID)

if (USE_SYSTEM_TINYXML)
    target_link_libraries(openmw-lib ${TinyXML_LIBRARIES})
endif()

if (NOT UNIX)
    target_link_libraries(openmw-lib ${SDL2MAIN_LIBRARY})
endif()

if(APPLE AND BUILD_OPENMW)
    if(OPENMW_IOS)
        # CMake owns the flat iOS bundle. Stage resources independently, then copy them after linking.
        set(BUNDLE_RESOURCES_DIR "${OpenMW_BINARY_DIR}/ios-resources")
    else()
        set(BUNDLE_RESOURCES_DIR "${APP_BUNDLE_DIR}/Contents/Resources")
    endif()

    set(OPENMW_RESOURCES_ROOT ${BUNDLE_RESOURCES_DIR})

    add_subdirectory(../../files/ ${CMAKE_CURRENT_BINARY_DIR}/files)
    if (OPENMW_RENDERER_METAL)
        add_dependencies(openmw metal-shaders)
    endif()

    if(OPENMW_IOS)
        get_generator_is_multi_config(ios_multi_config)
        if(ios_multi_config)
            foreach(config ${CMAKE_CONFIGURATION_TYPES})
                configure_file("${OpenMW_BINARY_DIR}/${config}/defaults.bin" "${BUNDLE_RESOURCES_DIR}/${config}/defaults.bin" COPYONLY)
                configure_file("${OpenMW_BINARY_DIR}/openmw.cfg" "${BUNDLE_RESOURCES_DIR}/${config}/openmw.cfg" COPYONLY)
                configure_file("${OpenMW_BINARY_DIR}/${config}/gamecontrollerdb.txt" "${BUNDLE_RESOURCES_DIR}/${config}/gamecontrollerdb.txt" COPYONLY)
            endforeach()
            set(IOS_RESOURCE_SOURCE "${BUNDLE_RESOURCES_DIR}/$<CONFIG>")
            set(IOS_VERSION_SOURCE "${OpenMW_BINARY_DIR}/$<CONFIG>/resources/version")
        else()
            configure_file("${OpenMW_BINARY_DIR}/defaults.bin" ${BUNDLE_RESOURCES_DIR} COPYONLY)
            configure_file("${OpenMW_BINARY_DIR}/openmw.cfg" ${BUNDLE_RESOURCES_DIR} COPYONLY)
            configure_file("${OpenMW_BINARY_DIR}/gamecontrollerdb.txt" ${BUNDLE_RESOURCES_DIR} COPYONLY)
            set(IOS_RESOURCE_SOURCE "${BUNDLE_RESOURCES_DIR}")
            set(IOS_VERSION_SOURCE "${OpenMW_BINARY_DIR}/resources/version")
        endif()
        add_custom_command(TARGET openmw POST_BUILD
            COMMAND ${CMAKE_COMMAND} -E copy "${IOS_VERSION_SOURCE}" "${IOS_RESOURCE_SOURCE}/resources/version"
            COMMAND ${CMAKE_COMMAND} "-DSOURCE=${IOS_RESOURCE_SOURCE}" "-DDESTINATION=$<TARGET_BUNDLE_DIR:openmw>"
                -P "${OpenMW_SOURCE_DIR}/cmake/ios/CopyResources.cmake")
    else()
        configure_file("${OpenMW_BINARY_DIR}/defaults.bin" ${BUNDLE_RESOURCES_DIR} COPYONLY)
        configure_file("${OpenMW_BINARY_DIR}/openmw.cfg" ${BUNDLE_RESOURCES_DIR} COPYONLY)
        configure_file("${OpenMW_BINARY_DIR}/gamecontrollerdb.txt" ${BUNDLE_RESOURCES_DIR} COPYONLY)
        add_custom_command(TARGET openmw POST_BUILD
            COMMAND ${CMAKE_COMMAND} -E copy "${OpenMW_BINARY_DIR}/resources/version" "${BUNDLE_RESOURCES_DIR}/resources/version")
        find_library(COCOA_FRAMEWORK Cocoa)
        find_library(IOKIT_FRAMEWORK IOKit)
        target_link_libraries(openmw ${COCOA_FRAMEWORK} ${IOKIT_FRAMEWORK})
    endif()

    if (FFmpeg_FOUND)
        target_link_options(openmw PRIVATE "LINKER:SHELL:-framework CoreVideo"
                                           "LINKER:SHELL:-framework CoreMedia"
                                           "LINKER:SHELL:-framework VideoToolbox"
                                           "LINKER:SHELL:-framework AudioToolbox")
        if(NOT OPENMW_IOS)
            target_link_options(openmw PRIVATE "LINKER:SHELL:-framework VideoDecodeAcceleration")
        endif()
    endif()
endif()

if (BUILD_WITH_CODE_COVERAGE)
    target_compile_options(openmw-lib PRIVATE --coverage)
    target_link_libraries(openmw-lib gcov)
    if (NOT ANDROID AND BUILD_OPENMW)
        target_compile_options(openmw PRIVATE --coverage)
        target_link_libraries(openmw gcov)
    endif()
endif()

if (NOT APPLE AND BUILD_OPENMW)
    install(TARGETS openmw RUNTIME_DEPENDENCY_SET openmw-dependencies)
endif()
