import DayhandCore
import Foundation

/// The sync engine and the server's queries, reachable from the repository's change callback and the history on any
/// thread.
final class EngineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: SyncEngine?
    private var runner: QueryRunner?
    private var signedIn = false

    func set(_ engine: SyncEngine?, queries: QueryRunner?) {
        lock.lock()
        self.engine = engine
        runner = queries
        if engine != nil { signedIn = true }
        lock.unlock()
    }

    func signOut() {
        lock.lock()
        signedIn = false
        lock.unlock()
    }

    /// Whether the Mac is signed in to a server, also while no session runs because it is connecting.
    var isSignedIn: Bool {
        lock.lock()
        defer { lock.unlock() }
        return signedIn
    }

    /// Whether a session with a server runs.
    var hasServer: Bool {
        lock.lock()
        defer { lock.unlock() }
        return engine != nil
    }

    /// The connected server's queries, or nil without one.
    var queries: QueryRunner? {
        lock.lock()
        defer { lock.unlock() }
        return runner
    }

    func poke() {
        lock.lock()
        let engine = engine
        lock.unlock()
        engine?.poke()
    }
}
