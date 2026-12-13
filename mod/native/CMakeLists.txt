# Builds the VD payload and the opt-in PICO Shell payload.
#
# vdhs_mark.c    - the canonical xrMarkApiClass(0x3b) reach-through
# vdhs_payload.c - Mono embedding loader (exports vdhs_payload_main)
# vdhs_layer.c   - compat layer: inline hooks on VD's bundled libopenxr_loader.so
# vdhs_pt.c      - zero-copy alpha hole in the VR projection swapchain (pt_hole)
#
# Built by zygisk/build.ps1 with the pinned NDK cmake/ninja.
cmake_minimum_required(VERSION 3.22)
project(vdhs_native C ASM)

set(VDHS_TARGET_PACKAGE "VirtualDesktop.Android" CACHE STRING "Exact target Android package name")
if(NOT VDHS_TARGET_PACKAGE MATCHES "^[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z][A-Za-z0-9_]*)+$")
    message(FATAL_ERROR "Invalid VDHS_TARGET_PACKAGE: '${VDHS_TARGET_PACKAGE}'")
endif()

# ShadowHook 2.0.1 (Git submodule: WolalaQAQ/shadowhook-static).
set(SH_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/third_party/shadowhook")
if(NOT EXISTS "${SH_ROOT}/CMakeLists.txt")
    message(FATAL_ERROR
        "ShadowHook submodule not found at '${SH_ROOT}'. "
        "Run 'git submodule update --init mod/native/third_party/shadowhook'.")
endif()
set(SHADOWHOOK_STATIC_NO_LINKER_MONITOR ON CACHE BOOL "" FORCE)
set(SHADOWHOOK_STATIC_NO_ELF_GAP OFF CACHE BOOL "" FORCE)
set(SHADOWHOOK_STATIC_HIDDEN_VISIBILITY ON CACHE BOOL "" FORCE)
set(SHADOWHOOK_STATIC_OPT_FLAG "-Os" CACHE STRING "" FORCE)
add_subdirectory("${SH_ROOT}" "${CMAKE_CURRENT_BINARY_DIR}/shadowhook" EXCLUDE_FROM_ALL)

add_library(vdhs SHARED vdhs_mark.c vdhs_payload.c vdhs_layer.c vdhs_hand.c vdhs_pt.c vdhs_caps.c vdhs_sym.c vdhs_battery.c)
set_target_properties(vdhs PROPERTIES
    OUTPUT_NAME "vdhs"
    PREFIX "lib"
    C_STANDARD 11)
target_compile_options(vdhs PRIVATE -O2 -fPIC -Wall -Wextra -Wno-unused-parameter)
target_link_options(vdhs PRIVATE "-Wl,-soname,libvdhs.so" "-Wl,--exclude-libs,ALL" "-Wl,--gc-sections"
    "-Wl,-z,max-page-size=16384")
target_link_libraries(vdhs PRIVATE shadowhook::static shadowhook::xdl_headers log dl)

# No runtime-service payload: suppression only changes the Shell's per-app rule.
add_library(vdhs_shell SHARED vdhs_shell.c vdhs_sym.c)
set_target_properties(vdhs_shell PROPERTIES OUTPUT_NAME "vdhs_shell" PREFIX "lib" C_STANDARD 11)
target_compile_definitions(vdhs_shell PRIVATE VDHS_TARGET_PACKAGE="${VDHS_TARGET_PACKAGE}")
target_compile_options(vdhs_shell PRIVATE -O2 -fPIC -Wall -Wextra -Wno-unused-parameter)
target_link_options(vdhs_shell PRIVATE "-Wl,-soname,libvdhs_shell.so" "-Wl,--exclude-libs,ALL" "-Wl,--gc-sections"
    "-Wl,-z,max-page-size=16384")
target_link_libraries(vdhs_shell PRIVATE shadowhook::static shadowhook::xdl_headers log dl)
