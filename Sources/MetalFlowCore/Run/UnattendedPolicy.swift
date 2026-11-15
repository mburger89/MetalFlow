import Foundation

/// What a run does when a node needs a person and nobody is watching (a run in CI, say).
public enum UnattendedPolicy: String, Codable, Hashable, Sendable, CaseIterable {
    /// The run waits as it always does and its state is saved. The command line only signals it with a different exit code.
    case park
    /// A question gets an automatic reply, and the recommended candidate is picked.
    case auto
    /// Any wait fails the node instead.
    case fail

    /// What an agent that asked a question is told when no one is there to answer.
    public static let autoReply = "No one is available to answer. Make the most reasonable choice yourself, say briefly which choice you made, and finish the task."
    /// How many automatic replies one node gets before it fails.
    public static let maxAutoReplies = 2
}

extension Run {
    /// True while an unattended `auto` run waits on a pick the engine is about to make itself, so a follower should
    /// not treat the run as settled.
    public var awaitsUnattendedAction: Bool {
        guard status == .needsYou, unattended == .auto else { return false }
        return needsYou.contains { _, item in
            if case .pickWinner(let recommended, let allFailed) = item { return recommended != nil && !allFailed }
            return false
        }
    }
}
