import Foundation
import Network

extension Mesh {
    /// Browse only when the paired-device list is visible. Yield previously saved
    /// LAN keys matching a service name, never unpaired device names. Nil means
    /// browsing is unavailable. Cancelling iteration releases the Bonjour browser.
    public static func nearby(_ keys: Set<Data>) -> AsyncStream<Set<Data>?> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            guard !keys.isEmpty else { continuation.finish(); return }
            let browser = NWBrowser(for: .bonjour(type: serviceType, domain: "local."), using: .tcp)
            browser.browseResultsChangedHandler = { results, _ in
                let names = Set(results.compactMap { result -> String? in
                    guard case let .service(name, _, _, _) = result.endpoint else { return nil }
                    return name
                })
                continuation.yield(keys.filter { names.contains(serviceName(for: $0)) })
            }
            browser.stateUpdateHandler = { state in
                switch state {
                case .ready: continuation.yield([])
                case .waiting: continuation.yield(nil)
                case .failed: continuation.yield(nil); continuation.finish()
                case .cancelled: continuation.finish()
                default: break
                }
            }
            continuation.onTermination = { _ in browser.cancel() }
            browser.start(queue: DispatchQueue(label: "app.foldreach.discovery"))
        }
    }
}
