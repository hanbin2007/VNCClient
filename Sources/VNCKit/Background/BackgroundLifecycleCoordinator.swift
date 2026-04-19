import Foundation
import UIKit
import BackgroundTasks
import Observation

/// Coordinates VNC session lifecycle with iOS application state.
///
/// Strategy (per architecture notes in README):
/// 1. On `willResignActive` (multitasking switcher, incoming call, etc.),
///    the UI freezes to the last frame immediately — no network I/O yet.
/// 2. After `gracePeriod` in background, the session disconnects cleanly
///    to avoid the OS killing the socket mid-read (which leaks TCP state
///    on the server).
/// 3. On `didBecomeActive`, if the session was suspended, we reconnect
///    using the bookmark's resolved host:port with exponential backoff.
/// 4. `BGProcessingTask` is used to schedule a reconnect attempt even if
///    the app is relaunched cold — the task handler re-creates the
///    controller from persisted bookmark state.
///
/// This is intentionally not a silent-audio / VoIP-PushKit keepalive. That
/// class of workaround burns battery and is fragile under memory pressure.
/// The optimization we bet on is reconnect speed, not background persistence.
@MainActor
@Observable
public final class BackgroundLifecycleCoordinator {
    nonisolated public static let reconnectTaskIdentifier = "dev.local.VNCClient.reconnect"

    public let policy: ReconnectPolicy
    public private(set) var isSuspended = false

    private let session: VNCSessionController
    private let gracePeriod: Duration
    private var graceTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var reconnectAttempt: Int = 0

    public init(
        session: VNCSessionController,
        policy: ReconnectPolicy = .init(),
        gracePeriod: Duration = .seconds(5)
    ) {
        self.session = session
        self.policy = policy
        self.gracePeriod = gracePeriod
        installObservers()
    }

    /// Explicit teardown — callers must invoke before dropping the last
    /// reference. We don't rely on `deinit` because Swift 6 rejects a
    /// MainActor-isolated deinit touching isolated state (observers array).
    public func stop() {
        graceTask?.cancel()
        reconnectTask?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver(_:))
        observers.removeAll()
    }

    // MARK: - Observers

    private func installObservers() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.willResignActiveNotification,
                                        object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleWillResignActive() }
        })
        observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                        object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleDidBecomeActive() }
        })
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                        object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleDidEnterBackground() }
        })
    }

    // MARK: - Lifecycle transitions

    private func handleWillResignActive() {
        // Cancel any in-flight reconnect — user may be tapping away deliberately.
        reconnectTask?.cancel()
        reconnectTask = nil
    }

    private func handleDidEnterBackground() {
        // Previous behaviour: disconnect the VNC session after a 5s grace
        // period to avoid the OS killing the socket mid-read. That was a
        // bet on reconnect speed over persistence.
        //
        // Now that `BackgroundAudioKeepAlive` plays a silent stream while
        // connected, the app stays in the "running" state rather than
        // being suspended, which means the socket survives iPad lock /
        // background transitions. Disconnecting here would be an
        // own-goal: we'd tear down a connection the OS was willing to
        // keep alive. BGTaskScheduler reconnect remains a fallback for
        // the rare case where audio keep-alive fails (interruption, media
        // services reset, low-power mode) AND the session actually drops.
        graceTask?.cancel()
        graceTask = nil
        VNCLog.background.info("entering background — holding session open via audio keep-alive")
    }

    private func handleDidBecomeActive() {
        graceTask?.cancel()
        graceTask = nil

        guard isSuspended else { return }
        isSuspended = false
        reconnectAttempt = 0
        startReconnectLoop()
    }

    // MARK: - Reconnect

    /// Starts (or restarts) the reconnect loop. Main-actor isolated; safe
    /// to call from lifecycle callbacks or from inside the session's
    /// `.disconnected` transition when the drop wasn't user-initiated.
    func startReconnectLoop() {
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                if case .connected = self.session.status { return }

                let attempt = self.reconnectAttempt
                guard let delay = self.policy.delay(forAttempt: attempt) else {
                    VNCLog.background.notice("Reconnect gave up after \(attempt, privacy: .public) attempts")
                    return
                }

                VNCLog.background.info("Reconnect attempt \(attempt, privacy: .public) after \(String(describing: delay), privacy: .public)")
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }

                self.session.connectForReconnect()
                self.reconnectAttempt += 1

                // Short settle window so we can tell whether the dial went through.
                try? await Task.sleep(for: .seconds(2))
                if case .connected = self.session.status {
                    self.reconnectAttempt = 0
                    return
                }
            }
        }
    }

    /// Called by the session when it transitions to `.disconnected`
    /// unexpectedly (network blip, server restart). Triggers auto-reconnect
    /// if the user didn't call `disconnect()` themselves AND the app is
    /// currently active (background drops are handled by the grace task).
    public func handleUnexpectedDisconnect() {
        guard !session.isUserInitiatedDisconnect,
              UIApplication.shared.applicationState == .active else { return }
        if reconnectTask == nil || reconnectTask?.isCancelled == true {
            reconnectAttempt = 0
        }
        startReconnectLoop()
    }

    // MARK: - BGTask

    /// Register the reconnect BGTask handler. Must be called from
    /// `App.init()` before `UIApplication.didFinishLaunching` returns.
    ///
    /// The `provider` is called on the main actor each time the handler
    /// fires, so callers can publish a fresh coordinator ref as sessions
    /// come and go without re-registering the task.
    nonisolated public static func registerBackgroundTasks(
        provider: @escaping @Sendable @MainActor () -> BackgroundLifecycleCoordinator?
    ) {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: reconnectTaskIdentifier,
            using: nil
        ) { task in
            // `BGTask` isn't Sendable; wrap it so the Task boundary compiles.
            // The handler closure is invoked once by BGTaskScheduler and not
            // concurrently dispatched elsewhere.
            let boxedTask = UncheckedSendableBox(task)
            Task { @MainActor in
                let task = boxedTask.value
                guard let c = provider() else {
                    task.setTaskCompleted(success: false)
                    return
                }
                task.expirationHandler = { [weak c] in
                    Task { @MainActor in c?.reconnectTask?.cancel() }
                }
                c.reconnectAttempt = 0
                c.startReconnectLoop()
                c.scheduleBackgroundReconnectTask()
                task.setTaskCompleted(success: true)
            }
        }
    }

    public func scheduleBackgroundReconnectTask() {
        let request = BGProcessingTaskRequest(identifier: Self.reconnectTaskIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            VNCLog.background.error("BGTask submit failed: \(String(describing: error), privacy: .public)")
        }
    }
}
