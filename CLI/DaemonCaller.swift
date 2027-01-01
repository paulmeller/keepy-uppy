import Foundation

/// Blocking daemon calls, for the verbs that make more than one.
///
/// `main.swift`'s own shape — send one message, let its reply end the process —
/// does not stretch to a verb that starts a session, waits an hour and then
/// stops it. Every call here is bounded, because the callers include hooks that
/// an AI coding tool is waiting on.
final class DaemonCaller {
    enum CallError: Error, Equatable {
        /// The daemon answered, and said no.
        case refused(String)
        /// Nothing usable came back: no daemon, a broken connection, a timeout.
        case unreachable(String)

        var message: String {
            switch self {
            case .refused(let message), .unreachable(let message): return message
            }
        }
    }

    let connection: NSXPCConnection
    private let timeout: TimeInterval

    init(timeout: TimeInterval) {
        self.connection = makeDaemonConnection()
        self.timeout = timeout
    }

    func startSession(_ session: Session) -> Result<String, CallError> {
        guard let data = try? JSONEncoder().encode(session) else {
            return .failure(.refused("internal error encoding session"))
        }
        return call { proxy, finish in
            proxy.startSession(data) { id, error in
                finish(id.map { .success($0) } ?? .failure(.refused(error ?? "failed")))
            }
        }
    }

    func stopSession(_ id: String) -> Result<Void, CallError> {
        call { proxy, finish in
            proxy.stopSession(id) { ok, error in
                finish(ok ? .success(()) : .failure(.refused(error ?? "failed")))
            }
        }
    }

    private func call<T>(
        _ send: (HelperProtocol, @escaping (Result<T, CallError>) -> Void) -> Void
    ) -> Result<T, CallError> {
        let reply = Reply<T>()
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            reply.deliver(.failure(.unreachable(error.localizedDescription)))
        } as? HelperProtocol
        guard let proxy else { return .failure(.unreachable("could not connect to the Keepy Uppy daemon")) }
        send(proxy, reply.deliver)
        return reply.wait(timeout: timeout)
            ?? .failure(.unreachable("timed out waiting for the daemon"))
    }

    /// First answer wins. The lock is for the timeout: a late reply may land on
    /// an XPC thread while the caller is giving up.
    private final class Reply<T> {
        private let lock = NSLock()
        private let semaphore = DispatchSemaphore(value: 0)
        private var value: Result<T, CallError>?

        func deliver(_ result: Result<T, CallError>) {
            lock.lock()
            defer { lock.unlock() }
            guard value == nil else { return }
            value = result
            semaphore.signal()
        }

        func wait(timeout: TimeInterval) -> Result<T, CallError>? {
            _ = semaphore.wait(timeout: .now() + timeout)
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }
}
