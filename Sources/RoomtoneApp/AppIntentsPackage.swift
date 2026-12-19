import AppIntents
import RTAppKit

/// The app's App Intents package (T36). The intents themselves live in RTAppKit (statically linked, testable);
/// listing its package here tells the App Intents runtime to include that module's metadata.
struct RoomtoneAppIntentsPackage: AppIntentsPackage {
    static var includedPackages: [any AppIntentsPackage.Type] { [RTAppKitIntentsPackage.self] }
}
