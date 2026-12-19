# The macOS launcher: a SwiftUI application on top of a C interface to the C++ components.

# swiftc links the launcher, and does not take the C++ standard library flag; libc++ is linked explicitly below.
string(REPLACE "-stdlib=libc++" "" CMAKE_EXE_LINKER_FLAGS "${CMAKE_EXE_LINKER_FLAGS}")

enable_language(Swift)

add_library(openmw-launcher-core STATIC
    core/launchercore.cpp
    core/launchercore.h
)

target_include_directories(openmw-launcher-core INTERFACE core)

# Linked privately, so that the dependencies' compile definitions and options do not reach the Swift code.
target_link_libraries(openmw-launcher-core PRIVATE
    components
    SDL2::SDL2
    OpenAL::OpenAL
)

set(LAUNCHER_SWIFT_SOURCES
    Sources/main.swift
    Sources/Core.swift
    Sources/GameSettings.swift
    Sources/LauncherSettings.swift
    Sources/ContentModel.swift
    Sources/Launcher.swift
    Sources/DataFilesModel.swift
    Sources/DisplayModel.swift
    Sources/SettingsModel.swift
    Sources/ImportModel.swift
    Sources/ModsModel.swift
    Sources/FomodInstaller.swift
    Sources/FomodSetupView.swift
    Sources/LauncherApp.swift
    Sources/MainView.swift
    Sources/DataFilesView.swift
    Sources/DisplayView.swift
    Sources/SettingsView.swift
    Sources/ImportView.swift
    Sources/ModsView.swift
)

add_executable(openmw-launcher ${LAUNCHER_SWIFT_SOURCES})

# The project's compiler warnings and definitions are for C and C++, which swiftc does not accept.
set_target_properties(openmw-launcher PROPERTIES
    COMPILE_OPTIONS ""
    COMPILE_DEFINITIONS ""
    INCLUDE_DIRECTORIES ""
    Swift_LANGUAGE_VERSION 5
    LINKER_LANGUAGE Swift
)

target_compile_options(openmw-launcher PRIVATE
    -import-objc-header ${CMAKE_CURRENT_SOURCE_DIR}/core/launchercore.h
)

target_link_libraries(openmw-launcher PRIVATE openmw-launcher-core c++)

# Room in the load commands for packaging (fixup_bundle) to point the libraries into the bundle.
target_link_options(openmw-launcher PRIVATE "LINKER:-headerpad_max_install_names")
