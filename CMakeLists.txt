cmake_minimum_required(VERSION 3.20)

set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0" CACHE STRING "Minimum macOS version")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64" CACHE STRING "Universal binary")

project(PipeHat VERSION 1.0.0 LANGUAGES CXX OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_OBJCXX_VISIBILITY_PRESET hidden)
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)

if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release)
endif()

# Host headers (plugin interface + Scintilla messages).
set(NPP_MACOS_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../../notepad-plus-plus-macos"
    CACHE PATH "Path to the Nextpad++ macOS source tree")

add_library(PipeHat SHARED
    src/core/HL7Lexer.cpp
    src/core/SegmentDB.cpp
    src/core/PHIScrubber.cpp
    src/mac/MllpTransport.cpp
    src/mac/ScintillaStyler.cpp
    src/mac/MessageTreePanelMac.mm
    src/mac/SettingsMac.mm
    src/mac/PipeHatPlugin.mm
)

target_include_directories(PipeHat PRIVATE
    src/core
    src/mac
    "${NPP_MACOS_ROOT}/src"
    "${NPP_MACOS_ROOT}/scintilla/include"
)

target_compile_options(PipeHat PRIVATE -fobjc-arc -Wall)

set_target_properties(PipeHat PROPERTIES
    PREFIX ""
    SUFFIX ".dylib"
    OUTPUT_NAME "PipeHat"
)

target_link_options(PipeHat PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")
target_link_libraries(PipeHat PRIVATE "-framework Cocoa")

install(TARGETS PipeHat
        LIBRARY DESTINATION "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/PipeHat")

# ── Standalone core harnesses (upstream tests, no UI / network deps) ────────
enable_testing()
foreach(t SegmentIDTest FieldPathTest FieldTreeTest MessageIndexTest
          MessageRefreshTest EndpointProfileTest)
    add_executable(${t} tests/${t}.cpp src/core/HL7Lexer.cpp src/core/PHIScrubber.cpp)
    target_include_directories(${t} PRIVATE src/core)
    add_test(NAME ${t} COMMAND ${t})
endforeach()

# macOS-specific harnesses for the rewritten layers.
add_executable(MllpLoopbackTest tests/MllpLoopbackTest.cpp src/mac/MllpTransport.cpp)
target_include_directories(MllpLoopbackTest PRIVATE src/core src/mac)
add_test(NAME MllpLoopbackTest COMMAND MllpLoopbackTest)

add_executable(TransformRunnerTest tests/TransformRunnerTest.cpp)
target_include_directories(TransformRunnerTest PRIVATE
    src/core src/mac
    "${NPP_MACOS_ROOT}/scintilla/include")
add_test(NAME TransformRunnerTest COMMAND TransformRunnerTest)
