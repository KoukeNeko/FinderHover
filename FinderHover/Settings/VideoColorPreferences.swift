import Foundation

enum VideoColorPreferences {
    static func migrate(in defaults: UserDefaults) {
        guard let legacy = defaults.object(forKey: "showVideoHDR") as? Bool else { return }
        for key in ["showVideoGamma", "showVideoGamut"] where defaults.object(forKey: key) == nil {
            defaults.set(legacy, forKey: key)
        }
    }
}
