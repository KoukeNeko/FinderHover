import Foundation

@main struct VideoColorPreferenceTests {
    static func main() {
        let suite = "FinderHover.Tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func check(_ legacy: Bool?, _ gamma: Bool?, _ gamut: Bool?) {
            defaults.removePersistentDomain(forName: suite)
            defaults.set(legacy, forKey: "showVideoHDR")
            defaults.set(gamma, forKey: "showVideoGamma")
            defaults.set(gamut, forKey: "showVideoGamut")
            VideoColorPreferences.migrate(in: defaults)
            precondition(defaults.object(forKey: "showVideoGamma") as? Bool == (gamma ?? legacy))
            precondition(defaults.object(forKey: "showVideoGamut") as? Bool == (gamut ?? legacy))
        }
        check(nil, nil, nil)
        check(false, nil, nil)
        check(true, nil, nil)
        check(true, false, nil)
        check(false, nil, true)
        check(true, false, false)
        check(false, nil, nil)
        defaults.set(true, forKey: "showVideoGamma")
        VideoColorPreferences.migrate(in: defaults)
        precondition(defaults.bool(forKey: "showVideoGamma"))
        print("Video color preference migration passed")
    }
}
