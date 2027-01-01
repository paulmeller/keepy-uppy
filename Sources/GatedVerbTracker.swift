import Foundation

/// **When this app may send the verbs it polls.**
///
/// Sending a verb the background service does not have costs this app its
/// connection and every session bound to it (`DaemonCapability`). The two gates
/// in `DaemonConnection.swift` answer that by asking once per process and giving
/// up for good on any doubt, which suits something sent a handful of times. It
/// does not suit telemetry, which is asked for every few seconds: the service
/// replaces itself after an update, so "too old" has to stop being true.
///
/// So the answer here belongs to the connection. Each new one is asked its
/// version, which every service answers, and the gated verbs follow only if that
/// clears them.
///
/// The version can still be wrong, because two local builds can share a number.
/// A call that fails on a build it has never worked on is therefore taken to
/// mean the verb is missing, and that build is not asked again. Without that,
/// one wrong answer would become one dropped connection per reconnect. A build
/// it *has* worked on keeps its clearance: the service merely went away.
///
/// Pure, so all of that is testable without a connection.
struct GatedVerbTracker {
    enum Step: Equatable {
        case askTheVersionFirst
        case send
        case refuse
    }

    private struct Attempt: Hashable {
        let verb: DaemonCapability.Verb
        let version: String
    }

    /// What the service on the *current* connection said it was.
    private var version: String?
    private var proven: Set<Attempt> = []
    private var refused: Set<Attempt> = []

    func nextStep(for verb: DaemonCapability.Verb) -> Step {
        guard let version else { return .askTheVersionFirst }
        guard DaemonCapability.supports(verb, versionReply: version),
              !refused.contains(Attempt(verb: verb, version: version)) else { return .refuse }
        return .send
    }

    mutating func connected(toVersion reply: String) { version = reply }

    /// Whatever answers next may be a different build.
    mutating func disconnected() { version = nil }

    /// `version` is the one the verb was sent to, which the caller has to have
    /// kept: by the time a failure is known, the connection is already gone.
    mutating func record(_ verb: DaemonCapability.Verb, sentTo version: String, answered: Bool) {
        let attempt = Attempt(verb: verb, version: version)
        if answered {
            proven.insert(attempt)
        } else if !proven.contains(attempt) {
            refused.insert(attempt)
        }
    }

    var currentVersion: String? { version }
}
