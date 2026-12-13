import Foundation

/// The test runner and the snapshot tool run the real app binary, so every
/// setting they touch (themes, sidebar layout, hidden favorites pointing at
/// temporary sandbox folders) would otherwise land in the developer's own
/// preferences. Save the app's defaults domain at launch and put it back when
/// the harness exits.
enum HarnessDefaults {
    private static var saved: [String: Any]?
    private static var domain: String?

    static func saveForRestoreAtExit() {
        guard domain == nil, let id = Bundle.main.bundleIdentifier else { return }
        domain = id
        saved = UserDefaults.standard.persistentDomain(forName: id)
        atexit { HarnessDefaults.restore() }
    }

    static func restore() {
        guard let id = domain else { return }
        if let saved { UserDefaults.standard.setPersistentDomain(saved, forName: id) }
        else { UserDefaults.standard.removePersistentDomain(forName: id) }
        UserDefaults.standard.synchronize()
    }
}
