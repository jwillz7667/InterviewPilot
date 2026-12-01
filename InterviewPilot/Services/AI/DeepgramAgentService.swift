import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Timing knobs for the agent connection. Production uses the defaults; tests
/// compress them so long-session behavior runs in milliseconds.
nonisolated struct AgentServiceTiming: Equatable, Sendable {
    var connectTimeout: Duration = .seconds(10)
    var watchdogInterval: Duration = .seconds(1)
    /// One send stuck this long means the socket is dead, not just slow.
    var audioSendTimeout: Duration = .seconds(3)
    var pingInterval: Duration = .seconds(5)
    var heartbeatTimeout: Duration = .seconds(6)
    /// No answer this long after a question: reconnect.
    var answerTimeout: Duration = .seconds(30)
    var keepAliveAfterSilence: Duration = .seconds(3)
    var keepAliveInterval: Duration = .seconds(5)
    var healthyAfter: Duration = ReconnectPolicy.healthyAfter
    /// Renew only after the provider has been quiet this long (between turns).
    var renewalQuietPeriod: Duration = .seconds(2)
    /// Renew only when the microphone has also been quiet this long.
    var renewalLocalQuietPeriod: Duration = .seconds(1)
    /// Completion events can be lost when a response is interrupted.
    var staleResponseAfter: Duration = .seconds(15)
    var minimumGapReportInterval: Duration = .seconds(20)
    /// A continuous outage this long ends automatic retries.
    var maximumOutage: Duration = .seconds(10 * 60)
    /// Audio sent into a dropped connection is replayed only if the
    /// replacement is ready within this time.
    var maximumReplayAge: Duration = .seconds(30)
    /// While offline, still probe this often in case reachability is stale.
    var offlineProbeInterval: Duration = .seconds(10)
    /// After a forced turn end, a transcript is expected within this time;
    /// otherwise the turn had no words and the speaking state is cleared.
    var forcedTurnSettle: Duration = .seconds(3)
    /// Multiplies reconnect delays; tests use a small value.
    var retryDelayScale: Double = 1
}

/// Personal-device connection to Deepgram. The only credential is the user's
/// Deepgram key; no application server, login token or OpenAI key is involved.
///
/// Long-interview rules:
/// - Retryable failures never run out of attempts. Backoff is capped at five
///   seconds, attempts pause while there is no network route and resume the
///   moment it returns, and only a continuous outage of `maximumOutage` stops.
/// - A short network stall drops the oldest queued audio and reports a gap; it
///   does not tear the connection down. A send stuck for `audioSendTimeout` or
///   a missing pong does.
/// - Audio already sent into a connection that drops before transcribing it
///   is replayed to the replacement, so an unfinished question is not lost.
/// - The connection is renewed rarely, only at a quiet turn boundary, before
///   Deepgram's two-hour limit or once its context is very large.
@MainActor
final class DeepgramAgentService {
    private(set) var state: AgentConnectionState = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }

    var onStateChange: ((AgentConnectionState) -> Void)?
    var onEvent: ((AgentEvent) -> Void)?
    var onAudioGap: (() -> Void)?

    // This queue is safe to access directly from the audio processing queue.
    nonisolated private let audioQueue = AgentAudioQueue()

    private let timing: AgentServiceTiming
    private let makeTransport: AgentTransportFactory
    private let pathMonitor: NetworkPathMonitoring
    private var transport: AgentTransport?
    private var receiveTask: Task<Void, Never>?
    private var sendTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var connectTimeoutTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var healthyTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var active = false
    private var apiKey = ""
    private var settings = AgentSessionSettings(prompt: "")
    private var history: [AgentHistoryMessage] = []
    private var reconnectPolicy = ReconnectPolicy()
    private var renewalPolicy = RenewalPolicy()
    private var sentAudio = SentAudioHistory()
    /// Keep audio captured between connections and deliver it to the next one.
    private var retainAudioOnReady = false
    /// Audio to send before the queue once the next connection is ready.
    private var replayOnReady: (audio: Data, capturedAt: ContinuousClock.Instant, trimmed: Bool)?
    private var outageStartedAt: ContinuousClock.Instant?
    private var hasBeenReady = false
    private var consecutiveTurnFailures = 0
    private var settingsSent = false
    private var userSpeaking = false
    /// Counts confirmed user turns, so a forced end can tell whether one followed.
    private var confirmedUserTurns = 0
    /// No speech has started since the last confirmed turn boundary.
    private var atTurnBoundary = true
    private var responseInProgress = false
    private var pendingAnswerSince: ContinuousClock.Instant?
    private var audioSendStarted: ContinuousClock.Instant?
    private var lastAudioSent = ContinuousClock.now
    private var lastLoudAudio: ContinuousClock.Instant?
    private var lastKeepAlive = ContinuousClock.now
    private var lastPing = ContinuousClock.now
    private var lastProviderEvent = ContinuousClock.now
    private var lastGapReport: ContinuousClock.Instant?
    private var pingDeadline: ContinuousClock.Instant?
    private var readySince = ContinuousClock.now
    private var providerRequestedRenewal = false

    /// The provider reported speech that has not reached a transcript yet.
    var isUserSpeaking: Bool { state == .ready && userSpeaking }
    /// When the microphone last sent audio loud enough to be speech.
    var lastLoudAudioAt: ContinuousClock.Instant? { lastLoudAudio }

    /// Microphone level above which audio counts as possible speech.
    static let speechLevelThreshold: Float = 0.01
    /// Pre-roll re-sent on a planned renewal.
    static let renewalPreRollBytes = 48_000

    init(timing: AgentServiceTiming = AgentServiceTiming(),
         pathMonitor: NetworkPathMonitoring? = nil,
         transportFactory: @escaping AgentTransportFactory = { URLSessionAgentTransport(request: $0) }) {
        self.timing = timing
        self.pathMonitor = pathMonitor ?? SystemNetworkPathMonitor()
        self.makeTransport = transportFactory
    }

    /// Connect returns immediately. Audio is accepted once the state is `.ready`.
    func connect(apiKey: String, settings: AgentSessionSettings, history: [AgentHistoryMessage] = []) {
        stop()
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            state = .failed(AgentClientError.missingKey.localizedDescription)
            return
        }
        do {
            _ = try DeepgramProtocol.settings(settings, history: history)
        } catch {
            state = .failed(error.localizedDescription)
            return
        }
        self.apiKey = key
        self.settings = settings
        self.history = history
        reconnectPolicy = ReconnectPolicy()
        outageStartedAt = nil
        hasBeenReady = false
        consecutiveTurnFailures = 0
        sentAudio = SentAudioHistory()
        replayOnReady = nil
        active = true
        pathMonitor.onChange = { [weak self] satisfied in self?.networkChanged(satisfied) }
        pathMonitor.onRouteChange = { [weak self] in self?.routeChanged() }
        pathMonitor.start()
        state = .connecting
        openConnection()
    }

    func stop() {
        active = false
        generation &+= 1
        reconnectTask?.cancel()
        reconnectTask = nil
        closeConnection(retainAudio: false)
        pathMonitor.onChange = nil
        pathMonitor.onRouteChange = nil
        pathMonitor.stop()
        apiKey = ""
        history = []
        retainAudioOnReady = false
        replayOnReady = nil
        sentAudio = SentAudioHistory()
        state = .idle
    }

    /// Updates the conversation used by the next connection (reconnect or renewal).
    func updateHistory(_ history: [AgentHistoryMessage]) {
        self.history = history
    }

    nonisolated func sendAudio(_ pcm: Data) {
        audioQueue.push(pcm)
    }

    /// Exactly one transport attempt. Returning means the socket sent the frame,
    /// not that the model accepted it. Observe `.inputRejected` and the matching
    /// user transcript; never replay on reconnect.
    func sendText(_ text: String) async throws {
        let payload = try DeepgramProtocol.injectUser(text)
        guard active, state == .ready, let transport else { throw AgentClientError.notReady }
        let current = generation
        // Mark the turn before awaiting so a renewal cannot start mid-send.
        responseInProgress = true
        pendingAnswerSince = .now
        do {
            try await transport.send(.text(payload))
        } catch {
            if isCurrent(current) {
                responseInProgress = false
                pendingAnswerSince = nil
                connectionFailed(error, transport: transport, generation: current)
            }
            throw AgentClientError.sendUncertain
        }
        guard isCurrent(current), state == .ready else { throw AgentClientError.sendUncertain }
    }

    /// Ends the current spoken turn now instead of waiting for end-of-turn
    /// detection. Audio already captured is delivered first (up to 300 ms) so
    /// the question's last words stay in this turn.
    func forceEndTurn() async throws {
        guard active, state == .ready else { throw AgentClientError.notReady }
        let current = generation
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(300))
        while audioQueue.bufferedBytes > 0 || audioSendStarted != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            guard isCurrent(current), state == .ready else { throw AgentClientError.notReady }
        }
        guard isCurrent(current), state == .ready, let transport else { throw AgentClientError.notReady }
        let turnsBefore = confirmedUserTurns
        do {
            try await transport.send(.text(DeepgramProtocol.forceEndTurn))
        } catch {
            if isCurrent(current) { connectionFailed(error, transport: transport, generation: current) }
            throw AgentClientError.sendUncertain
        }
        // A turn with no words ends without a transcript; do not keep reporting
        // speech that the provider has closed.
        let settle = timing.forcedTurnSettle
        Task { [weak self] in
            try? await Task.sleep(for: settle)
            guard let self, self.isCurrent(current), self.confirmedUserTurns == turnsBefore else { return }
            self.userSpeaking = false
            self.atTurnBoundary = true
        }
    }

    // MARK: Connection

    private func openConnection() {
        guard active else { return }
        generation &+= 1
        let current = generation
        settingsSent = false
        userSpeaking = false
        atTurnBoundary = true
        responseInProgress = false
        pendingAnswerSince = nil
        audioSendStarted = nil
        pingDeadline = nil
        providerRequestedRenewal = false

        var request = URLRequest(url: DeepgramProtocol.endpoint)
        request.timeoutInterval = 60
        request.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")
        let newTransport = makeTransport(request)
        transport = newTransport
        newTransport.resume()

        receiveTask = Task { [weak self, newTransport] in
            do {
                while !Task.isCancelled {
                    let message = try await newTransport.receive()
                    guard let self, self.isCurrent(current) else { return }
                    switch message {
                    case .text(let text):
                        try await self.receive(text, transport: newTransport, generation: current)
                    case .data:
                        // Suggestions stay silent. Deepgram may still generate
                        // and bill output speech; no playback is performed.
                        break
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.connectionFailed(error, transport: newTransport, generation: current)
            }
        }

        let timeout = timing.connectTimeout
        connectTimeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, self.isCurrent(current), self.state != .ready else { return }
            self.fail(DeepgramProtocol.failure(code: "CONNECT_TIMEOUT"), generation: current)
        }
    }

    private func receive(_ text: String, transport: AgentTransport, generation current: UInt64) async throws {
        guard isCurrent(current) else { return }
        let message: AgentServerMessage
        do {
            message = try DeepgramProtocol.decode(text)
        } catch {
            // One unreadable frame is not worth ending an interview over.
            return
        }
        lastProviderEvent = .now
        switch message {
        case .welcome:
            guard !settingsSent else { return }
            settingsSent = true
            // Welcome arrives first. No audio, ping, keepalive or injection
            // is sent before SettingsApplied.
            let payload = try DeepgramProtocol.settings(settings, history: history)
            try await transport.send(.text(payload))
        case .settingsApplied:
            guard settingsSent else {
                fail(DeepgramProtocol.failure(code: "INVALID_SETTINGS"), generation: current)
                return
            }
            guard state != .ready else { return }
            becomeReady(transport: transport, generation: current)
        case .event(let event):
            guard state == .ready else { return }
            switch event {
            case .userStartedSpeaking:
                userSpeaking = true
                atTurnBoundary = false
                responseInProgress = false
                pendingAnswerSince = nil
            case .userTranscript(let transcript):
                userSpeaking = false
                confirmedUserTurns &+= 1
                atTurnBoundary = true
                responseInProgress = true
                pendingAnswerSince = .now
                sentAudio.markTurnBoundary()
                renewalPolicy.recordUserTurn(characters: transcript.count)
            case .thinking:
                responseInProgress = true
                if pendingAnswerSince == nil { pendingAnswerSince = .now }
            case .assistantText(let answer):
                responseInProgress = true
                pendingAnswerSince = nil
                renewalPolicy.recordAssistantText(characters: answer.count)
                // A completed round trip proves the connection is healthy.
                markHealthy()
                consecutiveTurnFailures = 0
            case .responseFinished, .inputRejected:
                responseInProgress = false
                pendingAnswerSince = nil
            case .latency, .warning: break
            }
            onEvent?(event)
        case .error(let code):
            if state != .ready, settingsSent, settings.profile == .standard,
               ["INVALID_SETTINGS", "UNPARSABLE_CLIENT_MESSAGE"].contains(code) {
                useCompatibilitySettings(generation: current)
                return
            }
            fail(DeepgramProtocol.failure(code: code), generation: current)
        case .warning(let code):
            if code == "MAXIMUM_SESSION_LENGTH_APPROACHING" {
                providerRequestedRenewal = true
                return // Renewal is seamless; no need to alarm the user.
            }
            if let message = DeepgramProtocol.warning(code: code) { onEvent?(.warning(message)) }
        case .unknown: break
        }
    }

    private func becomeReady(transport: AgentTransport, generation current: UInt64) {
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        readySince = .now
        lastAudioSent = .now
        lastKeepAlive = .now
        lastPing = .now
        renewalPolicy.reset(seededCharacters: DeepgramProtocol.contextPlan(history).messages.reduce(0) { $0 + $1.content.count })
        var preface = Data()
        var reportGap = false
        if let replay = replayOnReady {
            if replay.capturedAt.duration(to: .now) <= timing.maximumReplayAge {
                preface = replay.audio
                reportGap = replay.trimmed
            } else {
                // Too old to belong to the current question: tell the user instead.
                reportGap = true
            }
        }
        replayOnReady = nil
        sentAudio.markTurnBoundary()
        beginAudioPump(transport: transport, generation: current, retainBufferedAudio: retainAudioOnReady, preface: preface)
        beginWatchdog(transport: transport, generation: current)
        scheduleHealthyMark(generation: current)
        retainAudioOnReady = false
        hasBeenReady = true
        state = .ready
        // After the state change, so the owner's "Reconnected" notice cannot hide it.
        if reportGap { reportAudioGap(force: true) }
    }

    /// Deepgram rejected the standard Settings during the handshake. Retry at
    /// once with the minimal configuration instead of ending the interview.
    private func useCompatibilitySettings(generation current: UInt64) {
        guard isCurrent(current) else { return }
        generation &+= 1
        closeConnection(retainAudio: true)
        retainAudioOnReady = true
        settings.profile = .compatibility
        onEvent?(.warning("Deepgram did not accept the optimized settings, so this session uses its basic configuration."))
        openConnection()
    }

    // MARK: Network reachability

    private func networkChanged(_ satisfied: Bool) {
        guard active else { return }
        guard satisfied else {
            // The route went away while connected: check the socket now instead
            // of waiting for the next scheduled ping.
            if state == .ready, let transport { probeHeartbeat(transport: transport, generation: generation, deadline: .seconds(2)) }
            return
        }
        switch state {
        case .waitingForNetwork, .reconnecting:
            // A route is back: reconnect now instead of waiting out the backoff.
            guard reconnectTask != nil else { return }
            reconnectTask?.cancel()
            reconnectTask = nil
            state = .reconnecting(attempt: max(1, reconnectPolicy.consecutiveFailures))
            openConnection()
        default:
            break
        }
    }

    /// A handover can strand the socket on the old interface; verify it now.
    private func routeChanged() {
        guard active, state == .ready, let transport else { return }
        probeHeartbeat(transport: transport, generation: generation, deadline: .seconds(3))
    }

    // MARK: Audio

    private func beginAudioPump(transport: AgentTransport, generation current: UInt64, retainBufferedAudio: Bool, preface: Data) {
        let signals = audioQueue.start(retainingBufferedAudio: retainBufferedAudio)
        let queue = audioQueue
        sendTask = Task { [weak self, transport] in
            // Replayed audio goes first, in batches, before newer audio.
            var offset = 0
            while offset < preface.count {
                guard let self, self.isCurrent(current), self.state == .ready else { return }
                let end = min(offset + DeepgramProtocol.maximumAudioBatchBytes, preface.count)
                let chunk = preface.subdata(in: offset..<end)
                guard await self.send(chunk, transport: transport, generation: current) else { return }
                offset = end
            }
            for await _ in signals {
                guard !Task.isCancelled else { return }
                while let pcm = queue.popBatch(maximumBytes: DeepgramProtocol.maximumAudioBatchBytes) {
                    guard let self, self.isCurrent(current), self.state == .ready else { return }
                    if queue.takeDroppedFlag() { self.reportAudioGap() }
                    guard await self.send(pcm, transport: transport, generation: current) else { return }
                }
                if queue.takeDroppedFlag(), let self, self.isCurrent(current) { self.reportAudioGap() }
            }
        }
    }

    /// Sends one audio batch and records it for possible replay.
    private func send(_ pcm: Data, transport: AgentTransport, generation current: UInt64) async -> Bool {
        let isSpeech = DeepgramProtocol.rms(ofPCM16: pcm) > Self.speechLevelThreshold
        // Recorded before the send: a batch in flight when the socket dies must
        // be replayable too. Replaying audio the provider did receive is harmless
        // because the replacement connection starts a fresh transcript.
        sentAudio.append(pcm, isSpeech: isSpeech)
        if isSpeech { lastLoudAudio = .now }
        audioSendStarted = .now
        do {
            try await transport.send(.data(pcm))
        } catch {
            connectionFailed(error, transport: transport, generation: current)
            return false
        }
        guard isCurrent(current) else { return false }
        audioSendStarted = nil
        lastAudioSent = .now
        return true
    }

    /// Dropped audio may have cut words from a question. Tell the user, at a
    /// limited rate, without interrupting the interview.
    private func reportAudioGap(force: Bool = false) {
        let now = ContinuousClock.now
        if !force, let last = lastGapReport, last.duration(to: now) < timing.minimumGapReportInterval { return }
        lastGapReport = now
        onAudioGap?()
    }

    // MARK: Watchdog

    private func beginWatchdog(transport: AgentTransport, generation current: UInt64) {
        let interval = timing.watchdogInterval
        watchdogTask = Task { [weak self, transport] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, self.isCurrent(current), self.state == .ready else { return }
                self.watchdogTick(transport: transport, generation: current)
            }
        }
    }

    private func watchdogTick(transport: AgentTransport, generation current: UInt64) {
        let now = ContinuousClock.now
        let quietFor = lastProviderEvent.duration(to: now)
        if let started = audioSendStarted, started.duration(to: now) > timing.audioSendTimeout {
            fail(DeepgramProtocol.failure(code: "AUDIO_SEND_TIMEOUT"), generation: current)
            return
        }
        if let deadline = pingDeadline, now > deadline {
            fail(DeepgramProtocol.failure(code: "HEARTBEAT_TIMEOUT"), generation: current)
            return
        }
        if let started = pendingAnswerSince, started.duration(to: now) > timing.answerTimeout {
            fail(DeepgramProtocol.failure(code: "NO_ANSWER"), generation: current)
            return
        }
        if responseInProgress, pendingAnswerSince == nil, quietFor > timing.staleResponseAfter { responseInProgress = false }

        // Renew only at a real turn boundary with both sides quiet. A stale
        // speaking flag never authorizes it: a long question can legitimately
        // run without provider events.
        let localQuiet = lastLoudAudio.map { $0.duration(to: now) > timing.renewalLocalQuietPeriod } ?? true
        if atTurnBoundary, !userSpeaking, !responseInProgress, quietFor > timing.renewalQuietPeriod, localQuiet,
           providerRequestedRenewal || renewalPolicy.shouldRenew(connectionAge: readySince.duration(to: now)) {
            renewConnection(generation: current)
            return
        }
        if lastAudioSent.duration(to: now) >= timing.keepAliveAfterSilence,
           lastKeepAlive.duration(to: now) >= timing.keepAliveInterval {
            lastKeepAlive = now
            Task { [weak self, transport] in
                do { try await transport.send(.text(DeepgramProtocol.keepAlive)) }
                catch { self?.connectionFailed(error, transport: transport, generation: current) }
            }
        }
        if pingDeadline == nil, lastPing.duration(to: now) >= timing.pingInterval {
            probeHeartbeat(transport: transport, generation: current, deadline: timing.heartbeatTimeout)
        }
    }

    /// Sends a ping; the watchdog fails the connection if no pong arrives in time.
    private func probeHeartbeat(transport: AgentTransport, generation current: UInt64, deadline: Duration) {
        let now = ContinuousClock.now
        let target = now.advanced(by: deadline)
        if let existing = pingDeadline, existing <= target { return }
        pingDeadline = target
        lastPing = now
        transport.sendPing { [weak self, transport] error in
            Task { @MainActor [weak self] in
                guard let self, self.isCurrent(current) else { return }
                if let error {
                    self.connectionFailed(error, transport: transport, generation: current)
                } else {
                    self.pingDeadline = nil
                }
            }
        }
    }

    private func scheduleHealthyMark(generation current: UInt64) {
        healthyTask?.cancel()
        let delay = timing.healthyAfter
        healthyTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.isCurrent(current), self.state == .ready else { return }
            self.markHealthy()
        }
    }

    private func markHealthy() {
        reconnectPolicy.connectionHealthy()
        outageStartedAt = nil
    }

    /// Planned, between-turn replacement. Captured audio keeps buffering (up to
    /// three seconds) and the newest sent audio is re-sent as pre-roll, so
    /// speech that starts during the switch is not clipped.
    private func renewConnection(generation current: UInt64) {
        guard isCurrent(current) else { return }
        replayOnReady = (sentAudio.tail(bytes: Self.renewalPreRollBytes), .now, false)
        generation &+= 1
        closeConnection(retainAudio: true)
        retainAudioOnReady = true
        state = .renewing
        openConnection()
    }

    private func connectionFailed(_ error: Error, transport: AgentTransport, generation current: UInt64) {
        guard isCurrent(current) else { return }
        if let clientError = error as? AgentClientError {
            fail(.init(message: clientError.localizedDescription, canRetry: false), generation: current)
        } else {
            // Do not include localizedDescription from networking/provider code:
            // some stacks put request headers or URLs in their error messages.
            fail(DeepgramProtocol.failure(code: "CONNECTION_LOST", httpStatus: transport.httpStatusCode), generation: current)
        }
    }

    private func fail(_ failure: AgentFailure, generation current: UInt64) {
        guard isCurrent(current) else { return }
        let now = ContinuousClock.now
        // An unfinished question was heard by the dropped connection: keep that
        // audio so the replacement hears the whole question.
        // The microphone's own level counts too: a silently dead socket never
        // reports the speech it swallowed.
        if state == .ready, !atTurnBoundary || userSpeaking || sentAudio.containsSpeech,
           !sentAudio.sinceTurnBoundary.isEmpty {
            replayOnReady = (sentAudio.sinceTurnBoundary, now, sentAudio.trimmedSpeech)
        }
        sentAudio.markTurnBoundary()
        generation &+= 1 // Invalidates every callback from the retired socket.
        let reconnectGeneration = generation

        // A concurrency limit right after our own socket closed usually clears
        // within seconds; it is only fatal for a brand-new session.
        var canRetry = failure.canRetry || (failure.isRateLimit && hasBeenReady)
        var message = failure.message
        if failure.isTurnFailure {
            consecutiveTurnFailures += 1
            if consecutiveTurnFailures >= 2 {
                message = "Deepgram could not generate answers several times in a row. Check the Deepgram project's model access and credit. Still retrying."
            }
        }
        if outageStartedAt == nil { outageStartedAt = now }
        if let started = outageStartedAt, started.duration(to: now) >= timing.maximumOutage { canRetry = false }

        closeConnection(retainAudio: canRetry)
        retainAudioOnReady = canRetry
        // A callback may explicitly stop the session; never reconnect against
        // that newer user decision.
        guard active, generation == reconnectGeneration else { return }
        guard canRetry else {
            active = false
            apiKey = ""
            retainAudioOnReady = false
            replayOnReady = nil
            audioQueue.stop()
            pathMonitor.onChange = nil
            pathMonitor.onRouteChange = nil
            pathMonitor.stop()
            let suffix = failure.canRetry ? " Automatic retries stopped. Check the connection and tap Resume." : ""
            state = .failed(message + suffix)
            return
        }
        let delay = reconnectPolicy.nextDelay(jitter: Double.random(in: 0...1),
                                              minimum: failure.isRateLimit ? .seconds(5) : .zero)
        onEvent?(.warning(message))
        if pathMonitor.isSatisfied {
            state = .reconnecting(attempt: reconnectPolicy.consecutiveFailures)
            scheduleReconnect(after: delay * timing.retryDelayScale, generation: reconnectGeneration)
        } else {
            // Offline: wait for the route instead of burning attempts, but probe
            // occasionally because reachability can be stale.
            state = .waitingForNetwork
            scheduleReconnect(after: timing.offlineProbeInterval, generation: reconnectGeneration)
        }
    }

    private func scheduleReconnect(after delay: Duration, generation reconnectGeneration: UInt64) {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.active, self.generation == reconnectGeneration else { return }
            self.reconnectTask = nil
            self.openConnection()
        }
    }

    private func isCurrent(_ candidate: UInt64) -> Bool {
        active && candidate == generation
    }

    private func closeConnection(retainAudio: Bool) {
        if retainAudio { audioQueue.detachConsumer() } else { audioQueue.stop() }
        receiveTask?.cancel()
        receiveTask = nil
        sendTask?.cancel()
        sendTask = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        healthyTask?.cancel()
        healthyTask = nil
        transport?.close()
        transport = nil
        audioSendStarted = nil
        pingDeadline = nil
        pendingAnswerSince = nil
    }

    isolated deinit {
        reconnectTask?.cancel()
        closeConnection(retainAudio: false)
        pathMonitor.stop()
    }
}
