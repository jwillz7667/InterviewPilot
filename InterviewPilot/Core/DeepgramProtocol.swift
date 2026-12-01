import Foundation

/// Transport-neutral types shared by the native client and the protocol tests.
nonisolated enum AgentConnectionState: Equatable, Sendable {
    case idle
    case connecting
    case ready
    /// Planned, between-turn replacement of a healthy connection. Audio keeps
    /// buffering and is delivered once the new connection is ready.
    case renewing
    case reconnecting(attempt: Int)
    /// No network route. Reconnects as soon as one returns.
    case waitingForNetwork
    case failed(String)

    var isReady: Bool { self == .ready }
}

nonisolated struct AgentHistoryMessage: Codable, Equatable, Sendable {
    enum Role: String, Codable, Sendable { case user, assistant }
    var role: Role
    var content: String

    init(role: Role, content: String) {
        self.role = role
        self.content = content
    }
}

nonisolated struct AgentLatency: Equatable, Sendable {
    let transcription: Double?
    let firstText: Double?
    /// Provider total measures first AUDIO, not first text displayed by this app.
    let total: Double?
}

nonisolated enum AgentEvent: Equatable, Sendable {
    case userStartedSpeaking
    case userTranscript(String)
    case assistantText(String)
    case thinking
    case responseFinished
    case latency(AgentLatency)
    case warning(String)
    /// A WebSocket send succeeded, but the provider did not accept the input.
    case inputRejected(String)
}

nonisolated enum AgentServerMessage: Equatable, Sendable {
    case welcome
    case settingsApplied
    case event(AgentEvent)
    case error(code: String)
    case warning(code: String)
    case unknown
}

nonisolated enum AgentClientError: LocalizedError, Equatable, Sendable {
    case missingKey
    case emptyPrompt
    case promptTooLong
    case notReady
    case emptyInput
    case inputTooLong
    case invalidMessage
    case sendUncertain
    case audioDrainTimeout

    var errorDescription: String? {
        switch self {
        case .missingKey: return "Add your Deepgram API key in Settings before starting."
        case .emptyPrompt: return "Add interview context before starting."
        case .promptTooLong: return "Interview context exceeds Deepgram's 25,000-character prompt limit. Shorten the resume or job description."
        case .notReady: return "Wait for the Deepgram connection to be ready, then try again."
        case .emptyInput: return "Enter a question first."
        case .inputTooLong: return "This question is too long. Use 8,000 characters or fewer."
        case .invalidMessage: return "Deepgram returned an unreadable message. Restart the session."
        case .sendUncertain: return "The connection changed while sending. Check the transcript before resending the question."
        case .audioDrainTimeout: return "Audio is still reaching Deepgram. Keep the microphone muted, wait a moment, then tap Answer now again."
        }
    }
}

nonisolated struct AgentFailure: Equatable, Sendable {
    let message: String
    let canRetry: Bool
    /// Provider concurrency limit. Fatal for a new session; on an automatic
    /// reconnect it usually means the previous socket has not been released yet.
    var isRateLimit = false
    /// A failure of one answer (model error or no reply), not of the connection.
    var isTurnFailure = false
}

/// Which Settings variant to send. `standard` uses the latency and resilience
/// options verified against Deepgram's published API spec. If Deepgram ever
/// rejects it (schema or model-catalog drift), the service retries once with
/// `compatibility`, the minimal configuration that is known to work.
nonisolated enum AgentSettingsProfile: Equatable, Sendable {
    case standard, compatibility
}

/// Per-interview inputs to the provider Settings message.
nonisolated struct AgentSessionSettings: Equatable, Sendable {
    var prompt: String
    /// Names and jargon (company, role, technologies) to bias transcription.
    var keyterms: [String] = []
    var profile: AgentSettingsProfile = .standard
}

nonisolated enum DeepgramProtocol {
    static let endpoint = URL(string: "wss://agent.deepgram.com/v1/agent/converse")!
    static let sampleRate = 16_000
    static let maximumPromptCharacters = 25_000
    static let maximumInputCharacters = 8_000
    /// History re-sent when a connection is (re)opened. Smaller history keeps
    /// the first answer on a new connection fast.
    /// Conversation re-sent when a connection is (re)opened. Consecutive
    /// same-role messages are merged, the newest turns are kept within this
    /// character budget, and older turns are summarized into the prompt, so
    /// the model keeps the whole interview in view without a slow first answer.
    static let maximumHistoryCharacters = 20_000
    static let maximumHistoryMessages = 200
    static let maximumDigestCharacters = 3_000
    /// Audio is captured in 80 ms chunks (Flux's recommended size: 2,560 bytes
    /// of 16 kHz PCM16). A backlog after a stall is drained in up to 320 ms sends.
    static let audioChunkSeconds = 0.08
    static let maximumAudioBatchBytes = 10_240

    /// No LLM endpoint or LLM credential is sent: every provider is managed and
    /// billed by Deepgram. Speech is generated by the provider but discarded.
    ///
    /// Standard profile (Deepgram AsyncAPI spec, checked 2026-12-01):
    /// - Flux end-of-turn: eager 0.4 starts the LLM before the turn is
    ///   confirmed (Deepgram's low-latency profile); 0.7 confirms; 5 s timeout.
    /// - `keyterms` (Flux only) biases recognition toward the role's vocabulary.
    /// - `think` is an ordered fallback list: the second model answers when the
    ///   first request fails or times out.
    /// - Output speech is 8 kHz mulaw, the smallest supported format, so the
    ///   unused audio competes as little as possible with microphone upload.
    /// - `speak` is also a fallback list, so a voice outage cannot fail a turn.
    static func settings(_ session: AgentSessionSettings, history: [AgentHistoryMessage]) throws -> String {
        let basePrompt = session.prompt
        guard !basePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentClientError.emptyPrompt
        }
        guard basePrompt.count <= maximumPromptCharacters else { throw AgentClientError.promptTooLong }
        let plan = contextPlan(history)
        let prompt = promptWithDigest(basePrompt, digest: plan.digest)
        let primaryThink: [String: Any] = [
            "provider": ["type": "open_ai", "model": "gpt-4.1-mini", "temperature": 0.3],
            "prompt": prompt
        ]
        let context: [String: Any] = ["messages": plan.messages.map {
            ["type": "History", "role": $0.role.rawValue, "content": $0.content]
        }]
        let input: [String: Any] = ["encoding": "linear16", "sample_rate": sampleRate]
        let fluxSpeak: [String: Any] = ["provider": ["type": "deepgram", "version": "v2", "model": "flux-kit-en"]]
        let body: [String: Any]
        switch session.profile {
        case .standard:
            var listen: [String: Any] = [
                "type": "deepgram", "version": "v2", "model": "flux-general-en",
                "eot_threshold": 0.7, "eager_eot_threshold": 0.4, "eot_timeout_ms": 5_000
            ]
            let keyterms = boundedKeyterms(session.keyterms)
            if !keyterms.isEmpty { listen["keyterms"] = keyterms }
            body = [
                "type": "Settings",
                "mip_opt_out": true,
                "audio": [
                    "input": input,
                    "output": ["encoding": "mulaw", "sample_rate": 8_000, "container": "none"]
                ],
                "agent": [
                    "listen": ["provider": listen],
                    "think": [
                        primaryThink,
                        ["provider": ["type": "open_ai", "model": "gpt-4.1-nano", "temperature": 0.3],
                         "prompt": prompt]
                    ],
                    "speak": [
                        fluxSpeak,
                        ["provider": ["type": "deepgram", "version": "v1", "model": "aura-2-thalia-en"]]
                    ],
                    "context": context
                ]
            ]
        case .compatibility:
            body = [
                "type": "Settings",
                "mip_opt_out": true,
                "audio": [
                    "input": input,
                    "output": ["encoding": "linear16", "sample_rate": 24_000, "container": "none"]
                ],
                "agent": [
                    "listen": ["provider": [
                        "type": "deepgram", "version": "v2", "model": "flux-general-en",
                        "eot_threshold": 0.7, "eot_timeout_ms": 5_000
                    ]],
                    "think": primaryThink,
                    "speak": fluxSpeak,
                    "context": context
                ]
            ]
        }
        return try json(body)
    }

    static let maximumKeyterms = 40
    static let maximumKeytermCharacters = 40

    /// Unique, trimmed vocabulary hints that help recognize names and jargon.
    static func boundedKeyterms(_ terms: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in terms {
            let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty, term.count <= maximumKeytermCharacters,
                  seen.insert(term.lowercased()).inserted else { continue }
            result.append(term)
            if result.count == maximumKeyterms { break }
        }
        return result
    }

    /// Retain the newest turns within a strict bound. This is a local history
    /// budget, not a claim about the provider's context window.
    static func boundedHistory(_ history: [AgentHistoryMessage]) -> [AgentHistoryMessage] {
        contextPlan(history).messages
    }

    /// Splits local history into the newest turns to replay verbatim and a
    /// compact digest of older ones.
    static func contextPlan(_ history: [AgentHistoryMessage]) -> (messages: [AgentHistoryMessage], digest: String?) {
        var merged: [AgentHistoryMessage] = []
        for message in history {
            let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if let last = merged.last, last.role == message.role {
                merged[merged.count - 1].content = last.content + "\n" + text
            } else {
                merged.append(AgentHistoryMessage(role: message.role, content: text))
            }
        }
        var kept: [AgentHistoryMessage] = []
        var remaining = maximumHistoryCharacters
        var index = merged.count
        while index > 0, kept.count < maximumHistoryMessages {
            let message = merged[index - 1]
            // Keep the end of long speech (the question) and the start of answers.
            let clipped = message.role == .user ? String(message.content.suffix(4_000)) : String(message.content.prefix(4_000))
            guard clipped.count <= remaining else { break }
            kept.append(AgentHistoryMessage(role: message.role, content: clipped))
            remaining -= clipped.count
            index -= 1
        }
        kept.reverse()
        guard index > 0 else { return (kept, nil) }
        var lines: [String] = []
        var budget = maximumDigestCharacters
        for message in merged[..<index].reversed() {
            let line: String
            switch message.role {
            case .user: line = "Heard: " + String(message.content.suffix(200))
            case .assistant: line = "Suggested: " + firstSentence(message.content, limit: 200)
            }
            guard line.count + 1 <= budget else { break }
            lines.append(line)
            budget -= line.count + 1
        }
        guard !lines.isEmpty else { return (kept, nil) }
        return (kept, lines.reversed().joined(separator: "\n"))
    }

    /// Adds the digest of older turns to the prompt when it fits the limit.
    static func promptWithDigest(_ prompt: String, digest: String?) -> String {
        guard let digest else { return prompt }
        let opening = "\n\n<earlier_interview_summary>\n"
        let closing = "\n</earlier_interview_summary>"
        let room = maximumPromptCharacters - prompt.count - opening.count - closing.count
        guard room >= 200 else { return prompt }
        return prompt + opening + String(digest.suffix(room)) + closing
    }

    private static func firstSentence(_ text: String, limit: Int) -> String {
        let end = text.firstIndex { ".!?".contains($0) }.map { text.index(after: $0) } ?? text.endIndex
        return String(text[..<end].prefix(limit))
    }

    /// Root-mean-square level of little-endian PCM16 audio, from 0 to 1.
    static func rms(ofPCM16 data: Data) -> Float {
        let count = data.count / 2
        guard count > 0 else { return 0 }
        var sum: Float = 0
        data.withUnsafeBytes { raw in
            for index in 0..<count {
                let sample = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))) / 32_768
                sum += sample * sample
            }
        }
        return (sum / Float(count)).squareRoot()
    }

    static func injectUser(_ text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AgentClientError.emptyInput }
        guard trimmed.count <= maximumInputCharacters else { throw AgentClientError.inputTooLong }
        return try json(["type": "InjectUserMessage", "content": trimmed])
    }

    static let keepAlive = "{\"type\":\"KeepAlive\"}"
    /// Ends the user's turn immediately (Flux listen provider only).
    static let forceEndTurn = "{\"type\":\"ForceEndTurn\"}"

    static func decode(_ text: String) throws -> AgentServerMessage {
        guard text.utf8.count <= 1_048_576,
              let data = text.data(using: .utf8),
              let message = try? JSONDecoder().decode(WireMessage.self, from: data) else {
            throw AgentClientError.invalidMessage
        }
        switch message.type {
        case "Welcome": return .welcome
        case "SettingsApplied": return .settingsApplied
        case "UserStartedSpeaking": return .event(.userStartedSpeaking)
        case "AgentThinking": return .event(.thinking)
        case "AgentAudioDone": return .event(.responseFinished)
        case "InjectionRefused":
            return .event(.inputRejected("Deepgram did not accept the typed question. Wait for the current speaker or answer to finish, then submit it again."))
        case "ConversationText":
            guard let content = message.content, !content.isEmpty else { return .unknown }
            switch message.role {
            case "user": return .event(.userTranscript(content))
            case "assistant": return .event(.assistantText(content))
            default: return .unknown
            }
        case "LatencyReport":
            return .event(.latency(AgentLatency(
                transcription: validLatency(message.sttLatency),
                firstText: validLatency(message.textLatency),
                total: validLatency(message.totalLatency)
            )))
        case "Error": return .error(code: message.code ?? "UNKNOWN")
        case "Warning":
            // Some provider versions report this race as a warning instead of
            // InjectionRefused. Do not mistake transport delivery for acceptance.
            if message.code == "INJECT_USER_MESSAGE_DURING_USER_SPEECH" {
                return .event(.inputRejected("Deepgram did not accept the typed question while speech was in progress. Wait for the speaker to finish, then submit it again."))
            }
            return .warning(code: message.code ?? "UNKNOWN")
        default: return .unknown // Forward-compatible with new provider events.
        }
    }

    /// Never surface provider descriptions: upstream errors can contain request
    /// payloads or credentials. Only fixed local messages reach the UI.
    static func failure(code: String, httpStatus: Int? = nil) -> AgentFailure {
        if httpStatus == 401 || httpStatus == 403 {
            return .init(message: "Deepgram rejected this API key. Check the key and its project permissions in Settings.", canRetry: false)
        }
        if httpStatus == 402 || ["INSUFFICIENT_CREDITS", "PAYMENT_REQUIRED", "INSUFFICIENT_BALANCE"].contains(code) {
            return .init(message: "Deepgram needs available credit on this key's project. Check the Deepgram account balance.", canRetry: false)
        }
        if httpStatus == 429 || code == "TOO_MANY_REQUESTS" {
            return .init(message: "Deepgram's connection limit was reached. Close other sessions and try again shortly.", canRetry: false, isRateLimit: true)
        }
        switch code {
        case "INVALID_AUTH", "INVALID_AUTHENTICATION", "UNAUTHORIZED", "FORBIDDEN":
            return .init(message: "Deepgram rejected this API key. Check its project and permissions in Settings.", canRetry: false)
        case "INVALID_SETTINGS", "UNPARSABLE_CLIENT_MESSAGE", "NON_SETTINGS_MESSAGE_BEFORE_SETTINGS", "SETTINGS_ALREADY_APPLIED":
            return .init(message: "Deepgram rejected the session configuration. Update the app or check model availability before retrying.", canRetry: false)
        case "USER_AUDIO_FORMAT":
            return .init(message: "The microphone audio format was rejected. Stop and restart the session.", canRetry: false)
        case "FAILED_TO_THINK":
            // Usually a transient model outage; a fresh connection often works.
            return .init(message: "Deepgram could not generate that answer. Reconnecting and retrying the question.", canRetry: true, isTurnFailure: true)
        case "NO_ANSWER":
            return .init(message: "Deepgram did not return an answer. Reconnecting and retrying the question.", canRetry: true, isTurnFailure: true)
        case "MAXIMUM_SESSION_LENGTH_REACHED":
            return .init(message: "Deepgram's session limit was reached. Reconnecting with your interview context.", canRetry: true)
        case "CONNECT_TIMEOUT":
            return .init(message: "Deepgram did not finish connecting in time. Check your internet connection.", canRetry: true)
        case "HEARTBEAT_TIMEOUT":
            return .init(message: "The Deepgram connection stopped responding. Reconnecting.", canRetry: true)
        case "AUDIO_SEND_TIMEOUT":
            return .init(message: "Audio stopped reaching Deepgram. Reconnecting; repeat the unfinished question when ready.", canRetry: true)
        default:
            return .init(message: "The Deepgram connection was interrupted. Reconnecting with your interview context.", canRetry: true)
        }
    }

    /// User-facing text for a provider warning, or nil when it needs no notice
    /// (for example speech-synthesis details this text-only app never plays).
    static func warning(code: String) -> String? {
        switch code {
        case "THINK_REQUEST_FAILED": return "The primary model did not respond. Deepgram answered with the fallback model."
        case "MAXIMUM_SESSION_LENGTH_APPROACHING": return "This connection is nearing Deepgram's session limit. It will reconnect between turns."
        case "INJECT_USER_MESSAGE_DURING_USER_SPEECH": return "Wait for the speaker to finish, then submit the typed question again."
        case "PROMPT_TOO_LONG": return "Deepgram shortened the interview context to fit its limit. Trim the resume or job text if answers miss details."
        case "FORCE_END_TURN_UNSUPPORTED": return "Answer now is not available on this connection. Wait for the speaker to finish."
        default: return nil
        }
    }

    private static func validLatency(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        return value
    }

    private static func json(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard let text = String(data: data, encoding: .utf8) else { throw AgentClientError.invalidMessage }
        return text
    }

    private struct WireMessage: Decodable {
        let type: String
        let role: String?
        let content: String?
        let code: String?
        let sttLatency: Double?
        let textLatency: Double?
        let totalLatency: Double?

        enum CodingKeys: String, CodingKey {
            case type, role, content, code
            case sttLatency = "stt_latency"
            case textLatency = "ttt_text_latency"
            case totalLatency = "total_latency"
        }
    }
}

/// A single, bounded PCM queue bridges the real-time audio thread to the socket.
/// No tasks are created per audio buffer. The bound keeps delay small: when the
/// network stalls the oldest audio is dropped and a gap is reported, but the
/// connection is not torn down for it. A stall long enough to matter is caught
/// by the send watchdog instead.
nonisolated final class AgentAudioQueue: @unchecked Sendable {
    /// Three seconds of 16 kHz mono PCM16.
    static let defaultMaximumBytes = 96_000

    private let lock = NSLock()
    private var frames: [Data] = []
    private var head = 0
    private var byteCount = 0
    private var enabled = false
    private var dropped = false
    let maximumBytes: Int
    private var continuation: AsyncStream<Void>.Continuation?

    init(maximumBytes: Int = AgentAudioQueue.defaultMaximumBytes) {
        self.maximumBytes = max(2, maximumBytes)
    }

    /// Every connection gets a fresh stream. Reusing an AsyncStream after its
    /// consumer was cancelled would leave reconnection permanently silent.
    /// `retainingBufferedAudio` keeps audio captured while a planned
    /// replacement connection was opening, so no words are lost in between.
    func start(retainingBufferedAudio: Bool = false) -> AsyncStream<Void> {
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let previous = lock.withLock { () -> AsyncStream<Void>.Continuation? in
            let old = continuation
            continuation = pair.continuation
            if !(retainingBufferedAudio && enabled) {
                clearLocked()
                dropped = false
            }
            enabled = true
            return old
        }
        previous?.finish()
        if bufferedBytes > 0 { pair.continuation.yield(()) }
        return pair.stream
    }

    /// Ends the current consumer but keeps accepting (bounded) audio for the
    /// next connection. Used only for planned, seamless renewal.
    func detachConsumer() {
        let previous = lock.withLock { () -> AsyncStream<Void>.Continuation? in
            let old = continuation
            continuation = nil
            return old
        }
        previous?.finish()
    }

    func stop() {
        let previous = lock.withLock { () -> AsyncStream<Void>.Continuation? in
            let old = continuation
            continuation = nil
            enabled = false
            clearLocked()
            dropped = false
            return old
        }
        previous?.finish()
    }

    func push(_ data: Data) {
        guard !data.isEmpty else { return }
        let signal = lock.withLock { () -> AsyncStream<Void>.Continuation? in
            guard enabled else { return nil }
            guard data.count <= maximumBytes, data.count.isMultiple(of: 2) else {
                dropped = true
                return continuation
            }
            while byteCount + data.count > maximumBytes, head < frames.count {
                byteCount -= frames[head].count
                frames[head] = Data()
                head += 1
                dropped = true
            }
            frames.append(data)
            byteCount += data.count
            compactLocked()
            return continuation
        }
        signal?.yield(())
    }

    func pop() -> Data? {
        lock.withLock {
            guard enabled, head < frames.count else { return nil }
            let frame = frames[head]
            frames[head] = Data()
            head += 1
            byteCount -= frame.count
            compactLocked()
            return frame
        }
    }

    /// Joins queued frames into one message of at most `maximumBytes`, so a
    /// backlog after a short stall drains in a few sends instead of dozens.
    func popBatch(maximumBytes limit: Int) -> Data? {
        lock.withLock {
            guard enabled, head < frames.count else { return nil }
            var batch = frames[head]
            frames[head] = Data()
            head += 1
            while head < frames.count, batch.count + frames[head].count <= limit {
                batch.append(frames[head])
                frames[head] = Data()
                head += 1
            }
            byteCount -= batch.count
            compactLocked()
            return batch
        }
    }

    func takeDroppedFlag() -> Bool {
        lock.withLock {
            let result = dropped
            dropped = false
            return result
        }
    }

    var bufferedBytes: Int { lock.withLock { byteCount } }

    private func clearLocked() {
        frames.removeAll(keepingCapacity: true)
        head = 0
        byteCount = 0
    }

    /// Amortized O(1) dequeue without unbounded growth of consumed slots.
    private func compactLocked() {
        if head == frames.count {
            frames.removeAll(keepingCapacity: true)
            head = 0
        } else if head > 256, head * 2 > frames.count {
            frames.removeFirst(head)
            head = 0
        }
    }

    deinit { continuation?.finish() }
}
