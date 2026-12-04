// MonitorPower virtual audio device: public constants.
//
// These strings are the contract with the Swift app (look devices up with
// kAudioHardwarePropertyTranslateUIDToDevice, i.e. AudioDevice.lookup(uid:)).
// Never change a UID once shipped: Core Audio and apps persist device choices by UID.
// Keep docs/driver.md in sync.

#pragma once

#include <cstdint>

namespace mpdev {

// Plug-in bundle.
inline constexpr const char* kBundleIdentifier = "com.monitorpower.driver";
inline constexpr const char* kFactoryUUID = "EA6BC58E-E1D6-493E-9F45-00E581C5A062";
inline constexpr const char* kManufacturer = "MonitorPower";
inline constexpr const char* kModelUID = "com.monitorpower.device.loopback";

// Pair 1: processed microphone.
//   "MonitorPower Mic"       visible, input-only, default-input capable. Apps record from it.
//   "MonitorPower Mic Feed"  hidden, output-only, never default. MonitorPower writes here.
inline constexpr const char* kMicUID = "com.monitorpower.device.mic";
inline constexpr const char* kMicName = "MonitorPower Mic";
inline constexpr const char* kMicFeedUID = "com.monitorpower.device.mic.feed";
inline constexpr const char* kMicFeedName = "MonitorPower Mic Feed";

// Pair 2: fallback system output.
//   "MonitorPower Output"        visible, output-only, default-output capable. Apps play here.
//   "MonitorPower Output Return" hidden, input-only, never default. MonitorPower reads here.
inline constexpr const char* kOutputUID = "com.monitorpower.device.output";
inline constexpr const char* kOutputName = "MonitorPower Output";
inline constexpr const char* kOutputReturnUID = "com.monitorpower.device.output.return";
inline constexpr const char* kOutputReturnName = "MonitorPower Output Return";

// Stream format: interleaved Float32, 2 channels, at one of these rates.
inline constexpr std::uint32_t kChannelCount = 2;
inline constexpr double kSupportedRates[] = {44100.0, 48000.0, 88200.0, 96000.0};
inline constexpr double kDefaultRate = 48000.0;

// Timing. The loopback is "zero offset in device time": a frame written at output sample
// time T is returned by a read at input sample time T. Wall-clock delay is therefore the
// writer's IO buffer + the reader's IO buffer (HAL scheduling), nothing extra is reported.
inline constexpr std::uint32_t kLatencyFrames = 0;
inline constexpr std::uint32_t kSafetyOffsetFrames = 0;
// Frames between zero time stamps (same value as Apple's NullAudio sample uses).
inline constexpr std::uint32_t kZeroTimeStampPeriod = 16384;

// Ring capacity per pair, in frames (power of two). Must exceed the largest
// write-to-read gap (writer buffer + reader buffer + offsets) plus one IO buffer.
// 65536 frames = 0.68 s at 96 kHz; the HAL caps IO buffers well below that.
inline constexpr std::uint32_t kRingFrames = 65536;

// All four devices tick off the same host clock (mach_absolute_time) with no drift,
// so they share one clock domain.
inline constexpr std::uint32_t kClockDomain = 0x4D504456; // 'MPDV'

// ---------------------------------------------------------------------------------------
// On-demand devices (T64). The four devices above are published only while MonitorPower.app
// has announced itself through a custom property on the plug-in object (found with
// kAudioHardwarePropertyTranslateBundleIDToPlugIn("com.monitorpower.driver")). Mirrored in
// Sources/MPAudio/VirtualDevicePresence.swift; keep both and docs/driver.md in sync.

#ifndef MPDEV_VERSION_STRING
#define MPDEV_VERSION_STRING "0.0.0"
#endif
// Driver version (CMake project version, also CFBundleShortVersionString).
inline constexpr const char* kDriverVersion = MPDEV_VERSION_STRING;
// Presence protocol version. Drivers without the info property (<= 0.1.x) are "protocol 0":
// devices always visible.
inline constexpr std::int32_t kPresenceProtocol = 1;

constexpr std::uint32_t FourCC(const char (&s)[5])
{
    return (std::uint32_t(std::uint8_t(s[0])) << 24) | (std::uint32_t(std::uint8_t(s[1])) << 16) |
           (std::uint32_t(std::uint8_t(s[2])) << 8) | std::uint32_t(std::uint8_t(s[3]));
}

// Plug-in object, read-only CFDictionary:
//   version (CFString), protocol (int), published (bool), announcers (int),
//   defaultTTL / minTTL / maxTTL (double, seconds).
inline constexpr std::uint32_t kPropertyDriverInfo = FourCC("MPdi");
// Plug-in object, settable CFDictionary (reading it returns the same dictionary as MPdi):
//   action  CFString "announce" (default) | "withdraw"
//   pid     int     announcer's process ID (the HAL's client PID wins when it supplies one)
//   ttl     double  seconds this announce stays valid, clamped to [min, max]; default below
// "announce" doubles as the heartbeat: the app repeats it every kPresenceHeartbeatSeconds.
inline constexpr std::uint32_t kPropertyPresence = FourCC("MPpr");

inline constexpr const char* kKeyAction = "action";
inline constexpr const char* kActionAnnounce = "announce";
inline constexpr const char* kActionWithdraw = "withdraw";
inline constexpr const char* kKeyPID = "pid";
inline constexpr const char* kKeyTTL = "ttl";
inline constexpr const char* kKeyVersion = "version";
inline constexpr const char* kKeyProtocol = "protocol";
inline constexpr const char* kKeyPublished = "published";
inline constexpr const char* kKeyAnnouncers = "announcers";
inline constexpr const char* kKeyDefaultTTL = "defaultTTL";
inline constexpr const char* kKeyMinTTL = "minTTL";
inline constexpr const char* kKeyMaxTTL = "maxTTL";

// Crash safety: an announce is valid for kPresenceDefaultTTL seconds unless refreshed.
inline constexpr double kPresenceDefaultTTL = 5.0;
inline constexpr double kPresenceMinTTL = 1.0;
inline constexpr double kPresenceMaxTTL = 60.0;
inline constexpr double kPresenceHeartbeatSeconds = 1.0; // what the app uses
// How often the driver checks deadlines while anyone is announced (no timer otherwise).
inline constexpr double kPresenceCheckSeconds = 0.25;
// Withdrawn device objects are kept alive this long before they are freed (on the presence
// queue), so a HAL call still in flight never drops the last reference on its own thread.
inline constexpr double kRetiredDeviceGraceSeconds = 10.0;

} // namespace mpdev
