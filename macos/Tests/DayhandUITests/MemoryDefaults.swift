import Foundation

/**
 * The app's settings for one test, held in memory. A suite with a name of its own (`UserDefaults(suiteName:)`) leaves
 * `<name>.plist` in ~/Library/Preferences, even after `removePersistentDomain`, and a folder with tens of thousands of
 * those files can stop macOS from reading any program's settings.
 *
 * Every typed getter and setter of `UserDefaults` goes through the four methods below.
 */
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    /// The registered defaults of this object only; the system keeps one set for the whole process.
    private var registered: [String: Any] = [:]

    init() {
        super.init(suiteName: nil)!
    }

    override func object(forKey defaultName: String) -> Any? {
        lock.withLock { values[defaultName] ?? registered[defaultName] }
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        lock.withLock { values[defaultName] = value }
    }

    override func removeObject(forKey defaultName: String) {
        lock.withLock { _ = values.removeValue(forKey: defaultName) }
    }

    override func register(defaults registrationDictionary: [String: Any]) {
        lock.withLock { registered.merge(registrationDictionary) { $1 } }
    }
}
