import Foundation
import Network

/// The socket under `RemoteCockpitRouter`. Agent only: the root helper must
/// never listen on a network, and the app may not be running.
///
/// It binds one address and never all of them. Traffic is plain HTTP, which is
/// enough because it goes no further than this Mac, or through Tailscale's own
/// encryption.
@MainActor
final class RemoteCockpitServer {
    /// Everything that, if it changes, means starting again.
    private struct Setup: Equatable {
        let config: RemoteCockpitConfig
        let address: String
    }

    private static let maxConnections = 16
    /// Long enough for the slowest answer, short enough that an idle connection
    /// does not hold a place.
    private static let connectionLifetime: TimeInterval = 20
    /// A port in use or a locked Keychain is not worth retrying every tick, and
    /// the second can put up a dialog each time.
    private static let retryDelay: TimeInterval = 300

    private let tokens: RemoteCockpitTokenStoring
    private unowned let actions: RemoteCockpitActions
    private var listener: NWListener?
    private var router: RemoteCockpitRouter?
    private var running: Setup?
    private var failed: (setup: Setup, at: Date)?
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    init(actions: RemoteCockpitActions, tokens: RemoteCockpitTokenStoring = KeychainSecretStore()) {
        self.actions = actions
        self.tokens = tokens
    }

    /// Called on every tick, so a change in Settings and Tailscale coming or
    /// going are both noticed within seconds.
    func update(to config: RemoteCockpitConfig, now: Date) async {
        guard config.enabled, RemoteCockpitConfig.allowedPorts.contains(config.port),
              let address = config.bindAddress(among: currentInterfaceAddresses()) else { return stop() }
        let wanted = Setup(config: config, address: address)
        guard wanted != running else { return }
        stop()
        if let failed, failed.setup == wanted, now.timeIntervalSince(failed.at) < Self.retryDelay { return }

        // Off the main thread: macOS may ask the user first.
        let tokens = tokens
        let token = await Task.detached { try? tokens.cockpitToken() }.value
        guard let token, !token.isEmpty else { return fail(wanted, "no token could be read from the Keychain") }
        start(wanted, token: token)
    }

    private func start(_ setup: Setup, token: String) {
        guard let ip = IPv4Address(setup.address), let port = NWEndpoint.Port(rawValue: setup.config.port) else { return }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(ip), port: port)
        parameters.allowLocalEndpointReuse = true
        let new: NWListener
        do { new = try NWListener(using: parameters) } catch { return fail(setup, error.localizedDescription) }

        // Everything runs on the main queue, which is what lets these handlers
        // assume the main actor.
        new.stateUpdateHandler = { [weak self, weak new] state in
            MainActor.assumeIsolated {
                guard let self, let new, self.listener === new else { return }
                switch state {
                case .ready: agentLogger.log("Remote cockpit is listening on \(setup.address, privacy: .public):\(setup.config.port)")
                case .failed(let error):
                    self.stop()
                    self.fail(setup, error.localizedDescription)
                default: break
                }
            }
        }
        new.newConnectionHandler = { [weak self, weak new] connection in
            MainActor.assumeIsolated {
                guard let self, let new, self.listener === new else { return connection.cancel() }
                self.accept(connection, config: setup.config)
            }
        }
        router = RemoteCockpitRouter(allowedHosts: setup.config.allowedHosts(boundTo: setup.address),
                                     token: token, actions: actions)
        listener = new
        running = setup
        failed = nil
        new.start(queue: .main)
    }

    private func stop() {
        listener?.cancel()
        listener = nil
        router = nil
        running = nil
        connections.values.forEach { $0.cancel() }
        connections = [:]
    }

    private func fail(_ setup: Setup, _ why: String) {
        failed = (setup, Date())
        agentLogger.error("Remote cockpit could not start: \(why, privacy: .public)")
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection, config: RemoteCockpitConfig) {
        guard connections.count < Self.maxConnections, let router,
              let peer = Self.address(of: connection.endpoint), config.accepts(peer: peer)
        else { return connection.cancel() }

        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            MainActor.assumeIsolated {
                switch state {
                case .failed: connection?.cancel()
                case .cancelled: self?.connections[id] = nil
                default: break
                }
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.connectionLifetime) { [weak connection] in
            connection?.cancel()
        }
        receive(on: connection, soFar: Data(), router: router, peer: peer)
    }

    private func receive(on connection: NWConnection, soFar: Data, router: RemoteCockpitRouter, peer: String) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { [weak self] data, _, isOver, error in
            MainActor.assumeIsolated {
                guard let self, error == nil else { return connection.cancel() }
                let received = soFar + (data ?? Data())
                switch RemoteCockpitRequest.parse(received) {
                case .incomplete:
                    if isOver { return connection.cancel() }
                    self.receive(on: connection, soFar: received, router: router, peer: peer)
                case .invalid(let status):
                    self.send(.message(status, "That request can't be read."), on: connection)
                case .complete(let request):
                    Task { @MainActor in
                        self.send(await router.response(to: request, from: peer, now: Date()), on: connection)
                    }
                }
            }
        }
    }

    private func send(_ response: RemoteCockpitResponse, on connection: NWConnection) {
        connection.send(content: response.serialized, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }

    /// From the bytes, because the printed form can have an interface name on it.
    private static func address(of endpoint: NWEndpoint) -> String? {
        guard case .hostPort(.ipv4(let address), _) = endpoint else { return nil }
        return address.rawValue.map(String.init).joined(separator: ".")
    }
}
