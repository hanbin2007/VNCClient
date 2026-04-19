import Foundation
import AVFoundation
import UIKit

/// Keeps the app alive in the background by playing a continuous stream
/// of silence.
///
/// iOS normally suspends an app a few seconds after it moves off-screen,
/// which kills the VNC socket. Declaring `UIBackgroundModes = audio` in
/// Info.plist AND actually producing audio (even silence) keeps the
/// process running, which in turn keeps the TCP socket open for as long
/// as the user is connected.
///
/// Design notes:
/// - `AVAudioSession.Category.playback` is the only category that keeps
///   audio running while backgrounded/locked. `.mixWithOthers` is critical
///   — without it, starting this engine would pause the user's music.
/// - Audio data is generated in-process via `AVAudioEngine` scheduling a
///   silent PCM buffer on repeat. This avoids shipping a .caf asset in the
///   bundle (one less thing to forget).
/// - Interruptions (phone call, Siri) are handled: on interruption-end
///   with `.shouldResume`, the engine restarts. Without this hook, a
///   single Siri invocation would silently terminate the keep-alive and
///   the connection would drop on next backgrounding.
/// - `AVAudioSession.mediaServicesWereResetNotification` re-activates the
///   session and restarts the engine. Rare but catastrophic otherwise.
@MainActor
public final class BackgroundAudioKeepAlive {
    public static let shared = BackgroundAudioKeepAlive()

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var silentBuffer: AVAudioPCMBuffer?
    private var observers: [NSObjectProtocol] = []
    public private(set) var isRunning = false

    private init() {}

    // MARK: - Public API

    /// Activate the audio session and start looping silent audio. Safe to
    /// call multiple times — subsequent calls are no-ops while running.
    public func start() {
        guard !isRunning else { return }

        let session = AVAudioSession.sharedInstance()
        do {
            // Playback + mixWithOthers: we keep the app alive without
            // ducking or stopping the user's music. Category must be set
            // BEFORE activation for the options to take effect.
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true, options: [])
        } catch {
            VNCLog.background.error("keepAlive audio session activate failed: \(String(describing: error), privacy: .public)")
            return
        }

        installObservers()

        if !startEngine() {
            // startEngine already logged. Leave observers in place so an
            // interruption-end / mediaServicesWereReset still has a chance
            // to bring us back to life on a future transition.
            return
        }

        isRunning = true
        VNCLog.background.notice("keepAlive: silent audio engine running (sampleRate=\(self.engine.mainMixerNode.outputFormat(forBus: 0).sampleRate, privacy: .public))")
    }

    /// Stop the audio engine and deactivate the session so any battery
    /// cost ends when the VNC session does. We pass `.notifyOthersOnDeactivation`
    /// so paused music apps resume cleanly.
    public func stop() {
        guard isRunning else { return }
        isRunning = false

        player.stop()
        engine.stop()

        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()

        do {
            try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        } catch {
            // Non-fatal: worst case we leak a session activation until the
            // next one replaces it.
            VNCLog.background.error("keepAlive deactivate failed: \(String(describing: error), privacy: .public)")
        }
        VNCLog.background.notice("keepAlive: stopped")
    }

    // MARK: - Engine

    /// Build + start the engine, schedule the silent looping buffer on the
    /// player, and play. Returns false on failure so the caller can leave
    /// `isRunning` accurate.
    private func startEngine() -> Bool {
        // Re-attach is idempotent per AVAudioEngine semantics — calling
        // attach again for the same node is harmless after a previous stop.
        if player.engine == nil {
            engine.attach(player)
        }
        let format = engine.outputNode.inputFormat(forBus: 0)
        engine.connect(player, to: engine.mainMixerNode, format: format)

        // One second of zeroed samples, looped. A shorter buffer burns
        // more CPU on scheduling; longer wastes little because it's all
        // zeros anyway. 1s is a comfortable middle ground.
        let sampleRate = format.sampleRate > 0 ? format.sampleRate : 44_100
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(sampleRate)
        ) else {
            VNCLog.background.error("keepAlive: failed to allocate silent buffer")
            return false
        }
        buffer.frameLength = buffer.frameCapacity
        // AVAudioPCMBuffer's backing memory is already zero-filled for a
        // fresh allocation, but setting it explicitly documents intent
        // and guards against a future AVFoundation change.
        if let chPtr = buffer.floatChannelData {
            for ch in 0..<Int(buffer.format.channelCount) {
                let ptr = chPtr[ch]
                for i in 0..<Int(buffer.frameLength) { ptr[i] = 0 }
            }
        }
        silentBuffer = buffer

        do {
            if !engine.isRunning {
                try engine.start()
            }
        } catch {
            VNCLog.background.error("keepAlive engine start failed: \(String(describing: error), privacy: .public)")
            return false
        }

        player.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)
        if !player.isPlaying {
            player.play()
        }
        return true
    }

    // MARK: - Interruption / reset recovery

    private func installObservers() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            // Extract the Sendable bits on the notification thread so we
            // don't drag a non-Sendable Notification across the actor hop.
            let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            Task { @MainActor [weak self] in
                self?.handleInterruption(typeRaw: typeRaw, optionRaw: optionRaw)
            }
        })
        observers.append(nc.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleMediaServicesReset() }
        })
        observers.append(nc.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            VNCLog.background.info("keepAlive: app entering background (audio path is expected to keep session alive)")
        })
    }

    private func handleInterruption(typeRaw: UInt?, optionRaw: UInt?) {
        guard let typeRaw, let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }

        switch type {
        case .began:
            VNCLog.background.notice("keepAlive: interruption began (engine paused by OS)")

        case .ended:
            let options = optionRaw.map(AVAudioSession.InterruptionOptions.init) ?? []
            let shouldResume = options.contains(.shouldResume)
            VNCLog.background.notice("keepAlive: interruption ended shouldResume=\(shouldResume ? "yes" : "no", privacy: .public)")
            guard shouldResume, isRunning else { return }
            do {
                try AVAudioSession.sharedInstance().setActive(true, options: [])
            } catch {
                VNCLog.background.error("keepAlive resume activate failed: \(String(describing: error), privacy: .public)")
                return
            }
            _ = startEngine()

        @unknown default:
            break
        }
    }

    /// `mediaServicesWereReset` means our AVAudioSession + engine objects
    /// are now pointing at defunct OS resources. Standard recovery is to
    /// re-activate and re-start from scratch.
    private func handleMediaServicesReset() {
        VNCLog.background.notice("keepAlive: media services reset — restarting engine")
        guard isRunning else { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true, options: [])
        } catch {
            VNCLog.background.error("keepAlive reset recovery activate failed: \(String(describing: error), privacy: .public)")
            return
        }
        _ = startEngine()
    }
}
