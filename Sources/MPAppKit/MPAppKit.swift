// MPAppKit — all logic, state, view models and SwiftUI views of the MonitorPower menu-bar app.
//
// The `MonitorPowerApp` executable is a thin `@main` wrapper around `MonitorPowerScenes` and
// `AppLifecycleDelegate`. Everything that touches audio goes through the protocols in
// `Services/Protocols.swift` so view models can be unit-tested with fakes; the live
// implementations are in `Services/LiveServices.swift`. See docs/app.md.
