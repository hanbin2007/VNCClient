import Foundation
import Network
import Observation

/// Browses the local network for Bonjour `_rfb._tcp` services.
///
/// The browser is main-actor isolated so the view can observe its state
/// directly and mutations happen on the UI thread. `NWBrowser`'s callbacks
/// bounce to the main actor via the configured queue + `Task { @MainActor }`.
///
/// Permission gotcha: on iOS 14+ the first use triggers the "Local Network"
/// permission prompt. If the user denies, `NWBrowser` silently returns no
/// results. `permissionState` exposes this to the UI so we can show the
/// "Open Settings" affordance.
@MainActor
@Observable
public final class BonjourBrowser {
    public enum State: Sendable, Equatable {
        case idle
        case browsing
        case denied
        case failed(String)
    }

    public private(set) var hosts: [DiscoveredHost] = []
    public private(set) var state: State = .idle

    private var browser: NWBrowser?
    private let serviceType: String
    private let queue = DispatchQueue(label: "dev.local.VNCClient.bonjour")

    public init(serviceType: String = "_rfb._tcp") {
        self.serviceType = serviceType
    }

    public func start() {
        guard browser == nil else { return }

        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: serviceType, domain: nil)
        let parameters = NWParameters()
        parameters.includePeerToPeer = false

        let browser = NWBrowser(for: descriptor, using: parameters)
        self.browser = browser

        browser.stateUpdateHandler = { [weak self] nwState in
            Task { @MainActor [weak self] in
                self?.handleStateChange(nwState)
            }
        }

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let snapshot = Self.reduce(results: results)
            Task { @MainActor [weak self] in
                self?.hosts = snapshot
                VNCLog.discovery.debug("Bonjour snapshot: \(snapshot.count, privacy: .public) hosts")
            }
        }

        state = .browsing
        browser.start(queue: queue)
    }

    public func stop() {
        browser?.cancel()
        browser = nil
        hosts = []
        state = .idle
    }

    private func handleStateChange(_ nwState: NWBrowser.State) {
        switch nwState {
        case .ready:
            state = .browsing
        case let .failed(error):
            VNCLog.discovery.error("Bonjour failed: \(String(describing: error), privacy: .public)")
            if case .dns(let code) = error, code == kDNSServiceErr_PolicyDenied {
                state = .denied
            } else {
                state = .failed(error.localizedDescription)
            }
        case .waiting(let error):
            VNCLog.discovery.notice("Bonjour waiting: \(String(describing: error), privacy: .public)")
        case .cancelled:
            state = .idle
        case .setup:
            break
        @unknown default:
            break
        }
    }

    /// Convert NWBrowser results into deduped `DiscoveredHost`s.
    /// Keyed by service name so IPv4+IPv6 duplicates collapse to one entry.
    /// Pure computation — runs on the NWBrowser callback queue, so marked
    /// `nonisolated` to escape the class-level `@MainActor`.
    nonisolated private static func reduce(results: Set<NWBrowser.Result>) -> [DiscoveredHost] {
        var byName: [String: DiscoveredHost] = [:]

        for result in results {
            guard case let .service(name, _, _, _) = result.endpoint else { continue }

            var txt: [String: String] = [:]
            if case let .bonjour(record) = result.metadata {
                // NWTXTRecord is a Collection of (key, Entry) pairs — iterate directly.
                for (key, entry) in record {
                    if case let .string(value) = entry {
                        txt[key] = value
                    }
                }
            }

            byName[name] = DiscoveredHost(
                id: name,
                serviceName: name,
                endpoint: result.endpoint,
                txtRecord: txt
            )
        }

        return byName.values.sorted { $0.serviceName.localizedCaseInsensitiveCompare($1.serviceName) == .orderedAscending }
    }
}
