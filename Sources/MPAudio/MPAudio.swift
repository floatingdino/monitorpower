// MPAudio — Core Audio plumbing for MonitorPower.
//
// * `AudioDevice`           — HAL device enumeration / lookup by UID, latencies.
// * `AudioDeviceMonitor`    — default-device / device-list / data-source / rate change notifications.
// * `PlayRecordSession`     — synchronous play+record measurement I/O (sample-accurate on one device,
//                             drift-compensated private aggregate across two).
// * `SystemAudioTap`        — process-tap spike (system audio → callback → optional output device).
// * `AudioPermissions`      — read-only TCC status (microphone, system audio capture).
//
// Nothing in this module changes system default devices, volumes or nominal sample rates.
// See docs/process-tap.md for the tap flow, permissions and gotchas.
