import Foundation
import StrandDesign

/// Fork-wide default preferences, registered at launch. Registered defaults only apply while the user
/// has not chosen a value, so anything set in Settings still wins.
enum ForkDefaults {
    static func register() {
        UserDefaults.standard.register(defaults: [
            // Show Strain on the familiar 0–21 axis (display-only; the stored value stays 0–100).
            UnitPrefs.effortScaleKey: EffortScale.whoop.rawValue,
            // The Athlete theme: lime accent on a plain dark canvas (matches the "Athlete" preset).
            AccentColor.storageKey: AccentColor.lime.rawValue,
            SceneBackgroundPrefs.enabledKey: false,
            AppearanceMode.storageKey: AppearanceMode.dark.rawValue,
        ])
    }
}
