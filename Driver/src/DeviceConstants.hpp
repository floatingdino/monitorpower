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

} // namespace mpdev
