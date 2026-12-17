import Foundation

/// Glide used to be called Freefall internally (bundle id dev.freefall.app). Carry over what it
/// learned and its settings once, so nothing is lost. API keys are not copied: macOS ties Keychain
/// items to the old app, so Glide asks for the key again on first launch.
enum Migration {
    static func fromFreefall() {
        let fm = FileManager.default
        let support = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let old = support.appendingPathComponent("Freefall"), new = support.appendingPathComponent("Glide")
        if fm.fileExists(atPath: old.path), !fm.fileExists(atPath: new.path) {
            try? fm.copyItem(at: old, to: new)
        }
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "migratedFromFreefall") else { return }
        defaults.set(true, forKey: "migratedFromFreefall")
        guard let oldDefaults = UserDefaults(suiteName: "dev.freefall.app") else { return }
        for key in ["provider", "openAIModel", "geminiModel", "voice", "speakRepliesV2", "actionSpeed", "streamScreen",
                    "streamFPS", "plannerModel", "showAgentCursor", "showActivity", "confirmRisky"]
        where defaults.object(forKey: key) == nil {
            if let v = oldDefaults.object(forKey: key) { defaults.set(v, forKey: key) }
        }
    }
}
