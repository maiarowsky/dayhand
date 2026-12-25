import Foundation

/// What leaves this Mac when it connects to [newServer]: the plan it holds is [oldServer]'s.
public struct PlanReplace: Hashable, Sendable {
    public let oldServer: String
    public let newServer: String
    public let tasks: Int
    /// Changes that never reached [oldServer].
    public let pending: Int
    public let projects: Int
    /// [oldServer] lacks some of the tasks, so they may be only on this Mac.
    public var onlyCopies = false
}

/// How many tasks (the trash included), waiting changes and projects a plan has, and whether its server lacks some of
/// the tasks it had.
public typealias PlanSize = (tasks: Int, pending: Int, projects: Int, onlyCopies: Bool)

/// Whether connecting replaces the plan on this Mac, as the Android app's `PlanSwitch`.
public enum PlanSwitch {
    /**
     * What connecting to [address] would replace, or nil when there is nothing to ask about: the same server again, a
     * Mac without a plan, or a plan that never had a server ([planServer] is nil), which goes to the first one. An
     * address that is none is left to the pairing.
     */
    public static func check(
        planServer: String?, address: String, tasks: Int, pending: Int, projects: Int = 0, onlyCopies: Bool = false
    ) -> PlanReplace? {
        guard let planServer, let newServer = otherServer(planServer: planServer, address: address) else { return nil }
        guard tasks + pending + projects > 0 else { return nil }
        return PlanReplace(
            oldServer: planServer, newServer: newServer, tasks: tasks, pending: pending, projects: projects, onlyCopies: onlyCopies
        )
    }

    /// The server at [address] when it is another one than [planServer], also for an empty plan; nil otherwise.
    public static func otherServer(planServer: String?, address: String) -> String? {
        guard let planServer, let newServer = PairingInput.normalizeServerUrl(address) else { return nil }
        return planServer.caseInsensitiveCompare(newServer) == .orderedSame ? nil : newServer
    }
}
