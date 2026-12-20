// RTAppKit — all logic, state, view models and SwiftUI views of the Roomtone menu-bar app.
//
// The `RoomtoneApp` executable is a thin `@main` wrapper around `RoomtoneScenes` and
// `AppLifecycleDelegate`. Everything that touches audio goes through the protocols in
// `Services/Protocols.swift` so view models can be unit-tested with fakes; the live
// implementations are in `Services/LiveServices.swift`. See docs/app.md.
