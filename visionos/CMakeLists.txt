# The visionOS app: the port, built as a subproject and packaged here, so
# the bundle identity and app settings live in this repository rather than
# in patches to the base. Configured by Scripts/build-visionos.sh.
cmake_minimum_required(VERSION 3.28)
project(diorama-one LANGUAGES C OBJC Swift)

if(NOT CMAKE_SYSTEM_NAME STREQUAL "visionOS")
    message(FATAL_ERROR "configure with -DCMAKE_SYSTEM_NAME=visionOS")
endif()
# One deployment target for every library, or the link mixes versions.
if(NOT CMAKE_OSX_DEPLOYMENT_TARGET)
    message(FATAL_ERROR "configure with -DCMAKE_OSX_DEPLOYMENT_TARGET (Scripts/build-visionos.sh sets it)")
endif()

# The HD pack downloader links the macOS-only system libcurl; the headset
# build carries no network code until something needs it.
set(PE_DESKTOP_MOD_DOWNLOADS OFF CACHE BOOL "" FORCE)
set(BUILD_TESTING OFF CACHE BOOL "" FORCE)
# The mod host with one mod: quick save slots (the game's own card save,
# made anywhere in the field). Nothing else from mods/ ships.
set(PE_MODS ON CACHE BOOL "" FORCE)
set(PE_MOD_LIST pe_quicksave CACHE STRING "" FORCE)

add_subdirectory(${CMAKE_CURRENT_LIST_DIR}/../third_party/parasite-eve-pc pe1)

set(PORT_DIR ${CMAKE_CURRENT_LIST_DIR}/../third_party/parasite-eve-pc)

# Every graphics pipeline must declare depth clip on visionOS; see
# shims/visionos_gpu.h. Force-include it into every compiled target of the
# port except SDL's, whose precompiled header the extra flag would break.
function(diorama_force_include dir)
    get_property(targets DIRECTORY ${dir} PROPERTY BUILDSYSTEM_TARGETS)
    foreach(t IN LISTS targets)
        get_target_property(type ${t} TYPE)
        if(type MATCHES "^(EXECUTABLE|STATIC_LIBRARY|OBJECT_LIBRARY|SHARED_LIBRARY|MODULE_LIBRARY)$")
            target_compile_options(${t} PRIVATE
                "$<$<COMPILE_LANGUAGE:C,OBJC>:SHELL:-include ${CMAKE_CURRENT_FUNCTION_LIST_DIR}/shims/visionos_gpu.h>")
        endif()
    endforeach()
    get_property(subdirs DIRECTORY ${dir} PROPERTY SUBDIRECTORIES)
    foreach(sub IN LISTS subdirs)
        if(NOT sub MATCHES "/external/SDL")
            diorama_force_include(${sub})
        endif()
    endforeach()
endfunction()
diorama_force_include(${PORT_DIR})

# SwiftUI owns the process (App.swift); the game's main becomes SDL_main
# and app_main.c runs it on a thread of its own.
set_source_files_properties(${PORT_DIR}/src/main/boot/main.c
    TARGET_DIRECTORY parasite-eve-pc
    PROPERTIES COMPILE_DEFINITIONS "main=SDL_main")
target_sources(parasite-eve-pc PRIVATE ${CMAKE_CURRENT_LIST_DIR}/app_main.c
    ${CMAKE_CURRENT_LIST_DIR}/room_snapshot.c
    ${CMAKE_CURRENT_LIST_DIR}/figure_atlas.c
    ${CMAKE_CURRENT_LIST_DIR}/background_bake.c)
target_include_directories(parasite-eve-pc PRIVATE ${CMAKE_CURRENT_LIST_DIR})

# The Swift host is a library of its own: in the game's target, Swift's C
# importer would see PsyZ's include path, whose setjmp.h breaks the system
# modules. It reaches the C side through DioramaBridge/module.modulemap, and
# its @main is the process entry.
add_library(diorama-host STATIC
    ${CMAKE_CURRENT_LIST_DIR}/App.swift
    ${CMAKE_CURRENT_LIST_DIR}/Screen.swift
    ${CMAKE_CURRENT_LIST_DIR}/Overlay.swift
    ${CMAKE_CURRENT_LIST_DIR}/Diorama.swift
    ${CMAKE_CURRENT_LIST_DIR}/PictureLayers.swift
    ${CMAKE_CURRENT_LIST_DIR}/DioramaControls.swift
    ${CMAKE_CURRENT_LIST_DIR}/FloorShape.swift
    ${CMAKE_CURRENT_LIST_DIR}/RoomWalls.swift)
set_target_properties(diorama-host PROPERTIES
    XCODE_ATTRIBUTE_SWIFT_INCLUDE_PATHS ${CMAKE_CURRENT_LIST_DIR}/DioramaBridge
    XCODE_ATTRIBUTE_SWIFT_VERSION 6.0)
target_link_libraries(parasite-eve-pc PRIVATE diorama-host)

# Render into a texture the app owns instead of an SDL window
# (patches/psyz/0003, patches/parasite-eve-pc/0001, patches/sdl/0001).
target_compile_definitions(psyz PUBLIC PSYZ_EXTERNAL_TARGET=1)

# Player 1 reads every connected controller (patches/psyz/0002): a PS VR2
# Sense pair is two devices, each half a pad.
target_compile_definitions(psyz PRIVATE PSYZ_MERGE_PADS=1)

# Two files share the basename frame_update.c in one object library; the
# Xcode generator cannot link that. Compile the render one through a shim.
get_target_property(original_sources parasite-eve-original SOURCES)
list(REMOVE_ITEM original_sources src/main/render/frame_update.c)
list(APPEND original_sources ${CMAKE_CURRENT_LIST_DIR}/shims/render_frame_update.c)
set_property(TARGET parasite-eve-original PROPERTY SOURCES ${original_sources})

# The signing team comes from the environment at configure time and is
# never written into the repository.
# Bundle identifiers are unique across Apple developer teams, so a device
# build names its own (Scripts/build-visionos.sh requires DIORAMA_BUNDLE_ID).
set(DIORAMA_BUNDLE_IDENTIFIER "com.example.parasite-avp" CACHE STRING "The app's bundle identifier")
set(DIORAMA_DISPLAY_NAME "Parasite AVP")
configure_file(${CMAKE_CURRENT_LIST_DIR}/Info.plist.in
               ${CMAKE_CURRENT_BINARY_DIR}/Info.plist @ONLY)

set_target_properties(parasite-eve-pc PROPERTIES
    MACOSX_BUNDLE TRUE
    MACOSX_BUNDLE_INFO_PLIST ${CMAKE_CURRENT_BINARY_DIR}/Info.plist
    XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER ${DIORAMA_BUNDLE_IDENTIFIER}
    XCODE_ATTRIBUTE_TARGETED_DEVICE_FAMILY "7"
    # The app icon: a three layer solid image stack (tools/icon), compiled
    # by actool into Assets.car, which also names it in the Info.plist.
    XCODE_ATTRIBUTE_ASSETCATALOG_COMPILER_APPICON_NAME "AppIcon"
    # No generated asset symbols: their Swift file imports Foundation with
    # the port's header paths in effect, where PsyZ's own setjmp.h shadows
    # the system's and the Swift compile fails.
    XCODE_ATTRIBUTE_ASSETCATALOG_COMPILER_GENERATE_ASSET_SYMBOLS "NO"
    XCODE_ATTRIBUTE_ASSETCATALOG_COMPILER_GENERATE_SWIFT_ASSET_SYMBOL_EXTENSIONS "NO")
# The catalog is compiled, not copied: a source placed in Resources. The
# property is set in the target's own directory (the port's), or the
# generator leaves the catalog out of every build phase.
set(DIORAMA_ASSETS ${CMAKE_CURRENT_LIST_DIR}/Assets.xcassets)
target_sources(parasite-eve-pc PRIVATE ${DIORAMA_ASSETS})
set_source_files_properties(${DIORAMA_ASSETS} TARGET_DIRECTORY parasite-eve-pc
    PROPERTIES MACOSX_PACKAGE_LOCATION Resources)

if(DEFINED ENV{DIORAMA_TEAM})
    set_target_properties(parasite-eve-pc PROPERTIES
        XCODE_ATTRIBUTE_DEVELOPMENT_TEAM $ENV{DIORAMA_TEAM}
        XCODE_ATTRIBUTE_CODE_SIGN_STYLE Automatic)
endif()
