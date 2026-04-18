import Foundation

/// Exponential-backoff reconnect policy with jitter.
///
/// Rationale: hammering the server at a fixed interval after a disconnect
/// degrades the user experience on flaky links. Exponential backoff caps
/// the damage, and jitter prevents herding when multiple sessions to the
/// same server (or a server that restarted) retry simultaneously.
public struct ReconnectPolicy: Sendable {
    public let initialDelay: Duration
    public let maxDelay: Duration
    public let multiplier: Double
    public let maxAttempts: Int?
    public let jitter: Double // 0.0 – 1.0 fraction of base delay

    public init(
        initialDelay: Duration = .milliseconds(500),
        maxDelay: Duration = .seconds(30),
        multiplier: Double = 2.0,
        maxAttempts: Int? = nil,
        jitter: Double = 0.2
    ) {
        self.initialDelay = initialDelay
        self.maxDelay = maxDelay
        self.multiplier = multiplier
        self.maxAttempts = maxAttempts
        self.jitter = max(0, min(1, jitter))
    }

    public func delay(forAttempt attempt: Int) -> Duration? {
        if let maxAttempts, attempt >= maxAttempts { return nil }

        let base = Double(initialDelay.components.seconds)
            + Double(initialDelay.components.attoseconds) * 1e-18
        let capped = Double(maxDelay.components.seconds)
            + Double(maxDelay.components.attoseconds) * 1e-18

        var d = base * pow(multiplier, Double(attempt))
        d = min(d, capped)
        if jitter > 0 {
            let spread = d * jitter
            d += Double.random(in: -spread...spread)
        }
        return .milliseconds(Int((d * 1000).rounded()))
    }
}
