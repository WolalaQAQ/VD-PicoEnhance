# Zygisk module library. Output must be named arm64-v8a.so and live in the
# module's zygisk/ directory (Magisk convention).
cmake_minimum_required(VERSION 3.22)
project(vdhs_zygisk LANGUAGES CXX)

set(VDHS_TARGET_PACKAGE "VirtualDesktop.Android" CACHE STRING "Exact target Android package name")
if(NOT VDHS_TARGET_PACKAGE MATCHES "^[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z][A-Za-z0-9_]*)+$")
    message(FATAL_ERROR "Invalid VDHS_TARGET_PACKAGE: '${VDHS_TARGET_PACKAGE}'")
endif()

add_library(vdhs_zygisk SHARED module.cpp vd_capability.cpp)
set_target_properties(vdhs_zygisk PROPERTIES
    OUTPUT_NAME "arm64-v8a"
    PREFIX "")
target_compile_definitions(vdhs_zygisk PRIVATE VDHS_TARGET_PACKAGE="${VDHS_TARGET_PACKAGE}")
target_compile_options(vdhs_zygisk PRIVATE
    -O2 -fPIC -Wall -Wextra -Wno-unused-parameter
    -fno-exceptions -fno-rtti -fno-threadsafe-statics)
target_link_options(vdhs_zygisk PRIVATE "-s")
# APP_STL=none equivalent: no C++ runtime.
target_link_libraries(vdhs_zygisk PRIVATE log dl)
