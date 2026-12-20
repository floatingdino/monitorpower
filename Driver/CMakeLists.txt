# Roomtone virtual audio device (AudioServerPlugIn on libASPL).
#
#   ./build.sh                 # configure + build + sign (ad-hoc) + test
#
# Output: Driver/build/RoomtoneDevice.driver (universal arm64 + x86_64, ad-hoc signed).
# Nothing here installs anything; see install.sh (run by the user, needs admin).

cmake_minimum_required(VERSION 3.20)

set(CMAKE_OSX_DEPLOYMENT_TARGET "14.4" CACHE STRING "Minimum macOS (matches the app)")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64" CACHE STRING "Architectures")

# 0.2.0: devices published on demand while Roomtone.app is announced (T64, presence
# protocol 1). 0.1.x published them always. The app reads this through the MPdi property.
project(RoomtoneDevice VERSION 0.2.0 LANGUAGES CXX)

if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release)
endif()

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)

option(RTDEV_TRACE "Send libASPL's verbose trace to syslog" OFF)
set(RTDEV_CODESIGN_ID "-" CACHE STRING "codesign identity ('-' = ad-hoc; empty = don't sign)")
set(RTDEV_OUTPUT_DIR "${CMAKE_CURRENT_SOURCE_DIR}/build" CACHE PATH "Where the .driver bundle goes")

set(RTDEV_EXECUTABLE "RoomtoneDevice")
set(RTDEV_BUNDLE_ID "com.roomtone.driver")
set(RTDEV_FACTORY_UUID "EA6BC58E-E1D6-493E-9F45-00E581C5A062") # keep == DeviceConstants.hpp
set(RTDEV_ENTRYPOINT "RoomtoneDeviceEntryPoint")
set(RTDEV_VERSION "${PROJECT_VERSION}")

find_library(CF_FRAMEWORK CoreFoundation REQUIRED)

# ---------------------------------------------------------------------------------------
# libASPL v3.1.2, vendored (see third_party/libASPL/VENDORED.md). Compiled directly from
# its pre-generated sources; upstream's CMakeLists needs a git checkout and Python/Jinja.

set(ASPL_DIR "${CMAKE_CURRENT_SOURCE_DIR}/third_party/libASPL")
set(ASPL_SOURCES
  Bridge.g.cpp Client.cpp Convert.cpp Device.cpp Device.g.cpp Dispatcher.cpp Driver.cpp
  MuteControl.cpp MuteControl.g.cpp Object.cpp Object.g.cpp Plugin.cpp Plugin.g.cpp
  Storage.cpp Stream.cpp Stream.g.cpp Strings.cpp Strings.g.cpp Tracer.cpp Uid.cpp
  VolumeControl.cpp VolumeControl.g.cpp VolumeCurve.cpp)
list(TRANSFORM ASPL_SOURCES PREPEND "${ASPL_DIR}/src/")

add_library(aspl STATIC ${ASPL_SOURCES})
target_include_directories(aspl SYSTEM PUBLIC "${ASPL_DIR}/include")
target_compile_options(aspl PRIVATE -w) # third-party: don't drown our warnings
target_link_libraries(aspl PUBLIC ${CF_FRAMEWORK})

# ---------------------------------------------------------------------------------------
# The plug-in bundle.

set(RTDEV_SOURCES
  src/Driver.cpp
  src/LoopbackDevice.cpp
  src/Presence.cpp)

set(RTDEV_WARNINGS -Wall -Wextra -Wno-unused-parameter -Werror=return-type)

configure_file(Info.plist.in "${CMAKE_CURRENT_BINARY_DIR}/Info.plist" @ONLY)

# Third-party notices travel inside the bundle (MIT requires the notice with binaries).
set(RTDEV_LICENSES
  "${ASPL_DIR}/LICENSE"
  "${ASPL_DIR}/LICENSE.apple2012"
  "${ASPL_DIR}/LICENSE.apple2020")
set_source_files_properties(${RTDEV_LICENSES} PROPERTIES
  MACOSX_PACKAGE_LOCATION "Resources/Licenses/libASPL")

add_library(RoomtoneDevice MODULE ${RTDEV_SOURCES} ${RTDEV_LICENSES})
target_include_directories(RoomtoneDevice PRIVATE src)
target_compile_options(RoomtoneDevice PRIVATE ${RTDEV_WARNINGS})
target_compile_definitions(RoomtoneDevice PRIVATE RTDEV_TRACE=$<BOOL:${RTDEV_TRACE}>
  RTDEV_VERSION_STRING="${RTDEV_VERSION}")
target_link_libraries(RoomtoneDevice PRIVATE aspl ${CF_FRAMEWORK})
target_link_options(RoomtoneDevice PRIVATE
  "LINKER:-exported_symbol,_${RTDEV_ENTRYPOINT}"
  "LINKER:-dead_strip")
set_target_properties(RoomtoneDevice PROPERTIES
  BUNDLE TRUE
  BUNDLE_EXTENSION "driver"
  PREFIX ""
  SUFFIX ""
  OUTPUT_NAME "${RTDEV_EXECUTABLE}"
  MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_BINARY_DIR}/Info.plist"
  LIBRARY_OUTPUT_DIRECTORY "${RTDEV_OUTPUT_DIR}"
  # Relink (and so re-sign, POST_BUILD below) when only Info.plist changes; otherwise the
  # copied plist would invalidate the existing signature on an incremental build.
  LINK_DEPENDS "${CMAKE_CURRENT_BINARY_DIR}/Info.plist")

if(NOT RTDEV_CODESIGN_ID STREQUAL "")
  add_custom_command(TARGET RoomtoneDevice POST_BUILD
    COMMAND codesign --force --sign "${RTDEV_CODESIGN_ID}" --timestamp=none
            "$<TARGET_BUNDLE_DIR:RoomtoneDevice>"
    COMMENT "Signing RoomtoneDevice.driver (identity '${RTDEV_CODESIGN_ID}')"
    VERBATIM)
endif()

# ---------------------------------------------------------------------------------------
# Tests (CTest). Nothing here talks to coreaudiod: the bundle test loads the built binary
# into the test process and drives it through the AudioServerPlugIn function table with a
# fake host, exactly as the HAL would, minus the HAL.

include(CTest)
if(BUILD_TESTING)
  add_executable(loopback_tests tests/LoopbackTests.cpp)
  target_include_directories(loopback_tests PRIVATE src)
  target_compile_options(loopback_tests PRIVATE ${RTDEV_WARNINGS})
  add_test(NAME loopback_tests COMMAND loopback_tests)

  add_executable(presence_tests tests/PresenceTests.cpp)
  target_include_directories(presence_tests PRIVATE src)
  target_compile_options(presence_tests PRIVATE ${RTDEV_WARNINGS})
  add_test(NAME presence_tests COMMAND presence_tests)

  add_executable(bundle_tests tests/BundleTests.cpp)
  target_include_directories(bundle_tests PRIVATE src)
  target_compile_options(bundle_tests PRIVATE ${RTDEV_WARNINGS})
  target_compile_definitions(bundle_tests PRIVATE RTDEV_VERSION_STRING="${RTDEV_VERSION}")
  target_link_libraries(bundle_tests PRIVATE ${CF_FRAMEWORK})
  add_dependencies(bundle_tests RoomtoneDevice)
  add_test(NAME bundle_tests
    COMMAND bundle_tests "$<TARGET_FILE:RoomtoneDevice>")

  add_test(NAME bundle_static_checks
    COMMAND "${CMAKE_CURRENT_SOURCE_DIR}/tests/check_bundle.sh"
            "$<TARGET_BUNDLE_DIR:RoomtoneDevice>" "${RTDEV_ENTRYPOINT}" "${RTDEV_FACTORY_UUID}"
            "${RTDEV_VERSION}")
endif()
