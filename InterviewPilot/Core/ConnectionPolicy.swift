import Foundation

/// Reconnect pacing for one interview. Retryable failures never run out of
/// attempts: delays grow to a small cap and the owner gives up only after a
/// long continuous outage (`AgentServiceTiming.maximumOutage`). A healthy
/// connection resets the pacing, so occasional blips always retry fast.
nonisolated struct ReconnectPolicy: Equatable, Sendable {
    /// A connection that stays ready this long, or completes a turn, is healthy.
    static let healthyAfter: Duration = .seconds(20)
    static let maximumDelay: Duration = .seconds(5)

    private(set) var consecutiveFailures = 0

    /// Delay before the next attempt. The first retry is fast because most
    /// drops are momentary.
    mutating func nextDelay(jitter: Double, minimum: Duration = .zero) -> Duration {
        consecutiveFailures += 1
        let base: Double
        switch consecutiveFailures {
        case 1: base = 0.25
        case 2: base = 1
        case 3: base = 2
        case 4: base = 4
        default: base = 5
        }
        let boundedJitter = min(max(jitter, 0), 1) * 0.25
        let delay = Duration.milliseconds(Int((base + boundedJitter) * 1_000))
        return max(delay, minimum)
    }

    mutating func connectionHealthy() {
        consecutiveFailures = 0
    }
}

/// When to replace a healthy connection between turns. Renewal is rare on
/// purpose: Deepgram closes sessions at two hours (warning at 1:55), and the
/// provider context grows with every turn, so a connection is renewed before
/// the limit or once its context is very large. Each renewal re-seeds the
/// conversation from local history, so nothing the model needs is lost.
nonisolated struct RenewalPolicy: Equatable, Sendable {
    static let maximumConnectionAge: Duration = .seconds(100 * 60)
    static let maximumContextCharactersPerConnection = 120_000

    private(set) var contextCharacters = 0

    /// Starts counting from the context the connection was seeded with.
    mutating func reset(seededCharacters: Int = 0) {
        contextCharacters = max(0, seededCharacters)
    }

    mutating func recordUserTurn(characters: Int) {
        contextCharacters += max(0, characters)
    }

    mutating func recordAssistantText(characters: Int) {
        contextCharacters += max(0, characters)
    }

    func shouldRenew(connectionAge: Duration) -> Bool {
        connectionAge >= Self.maximumConnectionAge
            || contextCharacters >= Self.maximumContextCharactersPerConnection
    }
}

/// Recently sent microphone audio, kept so it can be re-sent when the
/// connection that received it is replaced before transcribing it.
///
/// - `sinceTurnBoundary`: audio since the provider last confirmed a user turn,
///   capped at twenty seconds (enough for a question in progress plus the
///   time a silently dead socket takes to detect). After an unexpected drop
///   this holds the part of an unfinished question that the old connection
///   heard but never answered.
/// - `containsSpeech`: the microphone heard speech in that audio, even if the
///   provider never reported it (a dead socket delivers no events).
/// - `tail(bytes:)`: the newest audio, used as pre-roll on a planned renewal.
nonisolated struct SentAudioHistory: Equatable, Sendable {
    /// Twenty seconds of 16 kHz mono PCM16.
    static let maximumBytes = 640_000

    private struct Segment: Equatable, Sendable {
        var bytes: Int
        let isSpeech: Bool
    }

    private(set) var sinceTurnBoundary = Data()
    private var segments: [Segment] = []
    /// Audio still held contains speech.
    var containsSpeech: Bool { segments.contains { $0.isSpeech } }
    /// Speech of the current turn was dropped to stay within the bound, so a
    /// replay would miss part of it. Trimming silence does not count.
    private(set) var trimmedSpeech = false

    mutating func append(_ data: Data, isSpeech: Bool = false) {
        guard !data.isEmpty else { return }
        sinceTurnBoundary.append(data)
        segments.append(Segment(bytes: data.count, isSpeech: isSpeech))
        var overflow = sinceTurnBoundary.count - Self.maximumBytes
        guard overflow > 0 else { return }
        // Keep sample alignment when trimming the oldest audio.
        overflow += overflow % 2
        sinceTurnBoundary.removeSubrange(sinceTurnBoundary.startIndex..<(sinceTurnBoundary.startIndex + overflow))
        while overflow > 0, !segments.isEmpty {
            if segments[0].isSpeech { trimmedSpeech = true }
            if segments[0].bytes <= overflow {
                overflow -= segments[0].bytes
                segments.removeFirst()
            } else {
                segments[0].bytes -= overflow
                overflow = 0
            }
        }
    }

    /// The provider confirmed a user turn; earlier audio was transcribed.
    mutating func markTurnBoundary() {
        sinceTurnBoundary.removeAll(keepingCapacity: true)
        segments.removeAll(keepingCapacity: true)
        trimmedSpeech = false
    }

    func tail(bytes: Int) -> Data {
        let count = min(max(0, bytes - bytes % 2), sinceTurnBoundary.count)
        return Data(sinceTurnBoundary.suffix(count))
    }
}
