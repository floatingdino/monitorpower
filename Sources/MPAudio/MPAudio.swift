// MPAudio — Core Audio plumbing for MonitorPower.
//
// * `AudioDevice`           — HAL device enumeration / lookup by UID, latencies.
// * `AudioDeviceMonitor`    — default-device / device-list / data-source / rate change notifications.
// * `PlayRecordSession`     — synchronous play+record measurement I/O (sample-accurate on one device,
//                             drift-compensated private aggregate across two).
// * `SystemAudioTap`        — process tap (global, process include-list, device-scoped or a prepared
//                             `CATapDescription`) → callback → optional output device.
// * `MonitorPowerVirtualDevice` — UIDs / rates of the optional T18 virtual driver, installed check.
// * `AudioPermissions`      — read-only TCC status (microphone; system audio capture via a private-SPI
//                             diagnostic that is gated off in release builds).
//
// Nothing in this module changes system default devices, volumes or nominal sample rates.
// See docs/process-tap.md for the tap flow, permissions and gotchas.
