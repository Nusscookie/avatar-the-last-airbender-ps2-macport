cmake_minimum_required(VERSION 3.24)
set(AVATAR_MACOS 15.0) # oldest macOS; AI upscaling needs 26
set(CMAKE_OSX_DEPLOYMENT_TARGET ${AVATAR_MACOS} CACHE STRING "" FORCE)
project(AvatarPort LANGUAGES C CXX)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release)
endif()

# All dependencies are vendored: nothing is downloaded at build time.
set(D ${CMAKE_SOURCE_DIR}/third_party/deps)
foreach(n ELFIO FMT LIBDWARF RABBITIZER TOML11 SSE2NEON RAYLIB)
  string(TOLOWER ${n} l)
  set(FETCHCONTENT_SOURCE_DIR_${n} ${D}/${l} CACHE PATH "" FORCE)
endforeach()
set(FETCHCONTENT_FULLY_DISCONNECTED OFF)

set(PS2X_BUILD_TEST OFF CACHE BOOL "" FORCE)
set(PS2X_BUILD_STUDIO OFF CACHE BOOL "" FORCE)
set(PS2X_BUILD_ANALYZER OFF CACHE BOOL "" FORCE)
set(PS2X_ENABLE_FFMPEG OFF CACHE BOOL "" FORCE) # the game has no MPEG movies
set(PS2X_ENABLE_DEBUG_UI OFF CACHE BOOL "" FORCE)
set(PS2X_ENABLE_AGRESSIVE_LOGS OFF CACHE BOOL "" FORCE)
set(PS2X_ENABLE_RUNTIME_LOGS ON CACHE BOOL "" FORCE)
# Apple Silicon: SSE intrinsics in generated code map to NEON.
add_compile_definitions(USE_SSE2NEON)
include_directories(${D}/sse2neon)
# The PS2 multiplies and adds in two rounded steps; never fuse them.
add_compile_options(-ffp-contract=off)
add_subdirectory(third_party/ps2recomp EXCLUDE_FROM_ALL)

file(GLOB GENERATED CONFIGURE_DEPENDS ${CMAKE_SOURCE_DIR}/generated/*.cpp)
file(GLOB PORT_SRC CONFIGURE_DEPENDS ${CMAKE_SOURCE_DIR}/src/*.cpp ${CMAKE_SOURCE_DIR}/src/*.mm)
add_library(game_code STATIC ${GENERATED})
target_include_directories(game_code PRIVATE ${CMAKE_SOURCE_DIR}/generated)
target_link_libraries(game_code PUBLIC ps2_runtime)
target_compile_options(game_code PRIVATE -w -O1)
set_target_properties(game_code PROPERTIES UNITY_BUILD ON UNITY_BUILD_BATCH_SIZE 40)
target_precompile_headers(game_code PRIVATE
  ${CMAKE_SOURCE_DIR}/third_party/ps2recomp/ps2xRuntime/include/ps2_runtime_macros.h
  ${CMAKE_SOURCE_DIR}/third_party/ps2recomp/ps2xRuntime/include/ps2_runtime.h)

set(VU_PROGRAMS ${CMAKE_SOURCE_DIR}/generated_vu/vu_programs.cpp)
set_source_files_properties(${VU_PROGRAMS} PROPERTIES COMPILE_OPTIONS "-O2")
set_source_files_properties(${CMAKE_SOURCE_DIR}/src/gs_metal.mm ${CMAKE_SOURCE_DIR}/src/app_mac.mm ${CMAKE_SOURCE_DIR}/src/present.mm PROPERTIES COMPILE_OPTIONS "-fobjc-arc")
# The settings and first-start windows are written in Swift and linked into the game.
execute_process(COMMAND xcrun --show-sdk-path OUTPUT_VARIABLE SDK OUTPUT_STRIP_TRAILING_WHITESPACE)
execute_process(COMMAND xcrun --find swiftc OUTPUT_VARIABLE SWIFTC OUTPUT_STRIP_TRAILING_WHITESPACE)
get_filename_component(SWIFT_LIB ${SWIFTC}/../../lib/swift/macosx ABSOLUTE)
set(SWIFT_SRC ${CMAKE_SOURCE_DIR}/app/Settings.swift ${CMAKE_SOURCE_DIR}/app/Setup.swift ${CMAKE_SOURCE_DIR}/app/IconArt.swift)
set(SETTINGS_OBJ ${CMAKE_BINARY_DIR}/settings_window.o)
add_custom_command(OUTPUT ${SETTINGS_OBJ}
  COMMAND ${SWIFTC} -O -wmo -parse-as-library -module-name AvatarSettings -target arm64-apple-macos${AVATAR_MACOS} -sdk ${SDK}
          -import-objc-header ${CMAKE_SOURCE_DIR}/src/settings.h -emit-object -o ${SETTINGS_OBJ} ${SWIFT_SRC}
  DEPENDS ${SWIFT_SRC} ${CMAKE_SOURCE_DIR}/src/settings.h VERBATIM)
set_source_files_properties(${SETTINGS_OBJ} PROPERTIES EXTERNAL_OBJECT TRUE GENERATED TRUE)
add_executable(avatar_dev ${PORT_SRC} ${VU_PROGRAMS} ${SETTINGS_OBJ})
target_link_directories(avatar_dev PRIVATE ${SDK}/usr/lib/swift ${SWIFT_LIB})
target_link_options(avatar_dev PRIVATE -Wl,-rpath,/usr/lib/swift)
target_link_libraries(avatar_dev PRIVATE "-framework AppKit" "-framework SwiftUI" "-framework QuartzCore" "-framework MetalFX"
  "-framework VideoToolbox" "-framework CoreMedia" "-framework CoreVideo" "-framework ImageIO" "-framework UniformTypeIdentifiers")
target_link_libraries(avatar_dev PRIVATE -Wl,-force_load,$<TARGET_FILE:game_code> ps2_runtime)
add_dependencies(avatar_dev game_code)
set_target_properties(avatar_dev PROPERTIES LINK_DEPENDS $<TARGET_FILE:game_code>)
target_link_libraries(avatar_dev PRIVATE "-framework AudioToolbox" "-framework CoreAudio")

# Replays recorded GS command streams; compares the Metal renderer with the CPU reference.
file(GLOB GSREPLAY_SRC CONFIGURE_DEPENDS ${CMAKE_SOURCE_DIR}/tools/gsreplay/*.cpp ${CMAKE_SOURCE_DIR}/src/gs_*.mm)
add_executable(gsreplay EXCLUDE_FROM_ALL ${GSREPLAY_SRC})
target_link_libraries(gsreplay PRIVATE ps2_runtime "-framework Metal" "-framework Foundation")
target_link_libraries(avatar_dev PRIVATE "-framework Metal" "-framework Foundation")
