import Foundation

/// Which PlayFX this library was built for: the free GitHub edition, or the Mac App Store edition (compiled with
/// APPSTORE, which the desktop app's `appstore` Cargo feature turns on through PLAYFX_APPSTORE).
public enum Edition {
    /// True in the App Store edition.
    public static let isAppStore: Bool = {
        #if APPSTORE
        true
        #else
        false
        #endif
    }()

    /// The Keychain service for `base` ("PlayFX", "PlayFX — PSN"). The GitHub edition keeps the plain names; the App
    /// Store edition adds its bundle ID ("PlayFX (com.blankhexadecimal.playfx)"), so neither app reads the other's
    /// items (which would ask for the password across apps). Both stay on the legacy keychain.
    public static func keychainService(_ base: String, appStore: Bool = isAppStore,
                                       bundleID: String? = Bundle.main.bundleIdentifier) -> String {
        guard appStore else { return base }
        let id = bundleID.flatMap { $0.isEmpty ? nil : $0 } ?? "appstore"
        return "\(base) (\(id))"
    }
}
