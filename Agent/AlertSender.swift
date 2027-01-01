import Foundation

/// Sends the alerts `AlertPayloadBuilder` writes.
///
/// Compiled into the agent, the CLI, and the app, whose Settings pane sends a
/// test one. Not in `Shared/`: the root helper makes no network connections.
///
/// **Sends nothing inside XCTest**, whatever it is asked.
final class AlertSender {
    /// A redirect would carry the credentials in the request to another host.
    private final class RedirectBlocker: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private let secrets: AlertSecretStoring
    private let session = URLSession(configuration: .ephemeral)
    private let redirectBlocker = RedirectBlocker()
    /// Reading the Keychain can block, so it is never done on the caller's thread.
    private let queue = DispatchQueue(label: "au.com.workwireless.keepy-uppy.alerts")

    init(secrets: AlertSecretStoring = KeychainSecretStore()) { self.secrets = secrets }

    /// `completion` gets nil once the service has accepted it, or a sentence
    /// saying what went wrong. The sentence never contains the address: for
    /// Slack, Discord and Telegram that is the credential.
    func send(_ message: AlertMessage, config: AlertConfig, completion: @escaping (String?) -> Void) {
        guard !PreferencesSuite.isRunningTests else { return completion("Alerts are never sent by tests.") }
        queue.async { [self] in
            let request: URLRequest
            do {
                let secret = try secrets.secret(for: config.provider) ?? AlertSecret()
                request = try AlertPayloadBuilder.request(for: message, config: config, secret: secret)
            } catch let problem as AlertConfigProblem {
                return completion(problem.message)
            } catch let failure as KeychainSecretStore.Failure {
                return completion(failure.message)
            } catch {
                return completion(error.localizedDescription)
            }
            let task = session.dataTask(with: request) { _, response, error in
                if let error { return completion(error.localizedDescription) }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                completion((200..<300).contains(status)
                           ? nil : "\(config.provider.displayName) refused it (HTTP \(status)).")
            }
            task.delegate = redirectBlocker
            task.resume()
        }
    }
}
