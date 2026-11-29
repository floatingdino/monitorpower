import AppIntents
import MPAppKit

/// The app's App Intents package (T36). The intents themselves live in MPAppKit (statically linked, testable);
/// listing its package here tells the App Intents runtime to include that module's metadata.
struct MonitorPowerAppIntentsPackage: AppIntentsPackage {
    static var includedPackages: [any AppIntentsPackage.Type] { [MPAppKitIntentsPackage.self] }
}
