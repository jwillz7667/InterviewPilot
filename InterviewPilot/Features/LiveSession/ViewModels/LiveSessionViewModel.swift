import Foundation
import Observation
import UIKit

/// A status line shown in the session. Informational notices expire; errors
/// and input notices stay until something replaces them.
struct SessionNotice: Equatable, Identifiable {
    enum Kind { case info, connection, audio, input, error }
    let id = UUID()
    let text: String
    let kind: Kind

    var expiresAfter: Duration? {
        switch kind {
        case .info: return .seconds(6)
        case .connection, .audio: return .seconds(12)
        case .input, .error: return nil
        }
    }
}

/// Owns a single interview. Provider credentials never enter saved configuration/history.
///
/// The session is designed to run unattended for a full interview: network
/// drops reconnect automatically (and wait for the network when offline),
/// audio problems restart capture, slow answers only clear the spinner, a
/// question cut off by a drop is retried once, and nothing short of a
/// non-recoverable error (bad key, no credit, a long outage) or the user's
/// own Pause stops it.
@MainActor
@Observable
final class LiveSessionViewModel {
    let configuration: InterviewConfiguration
    let agent = DeepgramAgentService()
    let audio = AudioCaptureService()
    let id = UUID()
    let startedAt = Date()
    private(set) var connectionState: AgentConnectionState = .idle
    private(set) var transcript = LiveTranscript()
    private(set) var isRunning = false
    private(set) var isStarting = false
    private(set) var microphoneEnabled = true
    var rejectedQuestion = ""
    private(set) var notice: SessionNotice?
    private(set) var saveError: String?
    private(set) var elapsedSeconds: TimeInterval = 0
    /// Increments when a new suggestion starts, for haptics.
    private(set) var answerRevision = 0
    /// Spoken announcement for VoiceOver when a new suggestion starts.
    private(set) var announcement: String?
    /// The last heard turn received no answer (the model judged it was not a question).
    private(set) var lastTurnUnanswered = false

    @ObservationIgnored private let store: LocalInterviewStore
    @ObservationIgnored private var lifetime = UUID()
    @ObservationIgnored private var responseTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var speechTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var clockTask: Task<Void, Never>?
    @ObservationIgnored private var checkpointTask: Task<Void, Never>?
    @ObservationIgnored private var practiceStartAttempts = 0
    @ObservationIgnored private var pausedForBackground = false
    @ObservationIgnored private var activeSince: Date?
    @ObservationIgnored private var accumulatedActiveSeconds: TimeInterval = 0
    @ObservationIgnored private var resentTypedQuestions: Set<String> = []
    /// Only the latest microphone toggle may take effect after an await.
    @ObservationIgnored private var microphoneToggle = 0
    /// When the current span of unconfirmed speech began, to bound the timer.
    @ObservationIgnored private var speechSpanStartedAt: Date?
    @ObservationIgnored private var retryNoticeID: UUID?

    /// A response with no new provider events for this long stops showing a
    /// spinner. Recovery of a dead connection is the agent watchdog's job.
    static let responseQuietTimeout: Duration = .seconds(12)
    /// Speech with no transcript for this long is treated as ended (noise,
    /// a false start, or a muted mic), so manual input is not blocked.
    static let speechQuietTimeout: Duration = .seconds(15)
    /// Loud audio keeps a speech span open at most this long without a transcript.
    static let maximumSpeechSpan: TimeInterval = 90
    /// Saves are coalesced so a streaming answer is written a few times, not per sentence.
    static let checkpointDelay: Duration = .milliseconds(1_500)
    static let maximumPracticeStartAttempts = 3
    static let practiceStartInstruction = "Start the practice interview with one role-specific question."
    static let retryInstruction = "The connection dropped before you replied to the last transcript message. Reply to it now, following your instructions."
    static let answerNowInstruction = "Write the suggested answer to the interviewer's most recent question now."
    static let cutOffInstruction = "Your previous reply was cut off by a dropped connection. Send your complete previous reply again, following your instructions."
    static let cutOffPrefix = "Your previous reply to this request was cut off by a dropped connection. "

    init(configuration: InterviewConfiguration, store: LocalInterviewStore) {
        self.configuration = configuration
        self.store = store
        audio.onAudioBuffer = { [weak agent] data in agent?.sendAudio(data) }
        audio.onInterruption = { [weak self] began in
            guard let self, self.isRunning else { return }
            if began {
                self.show("Listening paused by a call or another app. It resumes when the interruption ends or when you return to the app. Typed questions still work.", .audio)
            } else {
                self.show("Listening resumed.", .info)
            }
        }
        audio.onRecovered = { [weak self] message in
            guard let self, self.isRunning else { return }
            self.show(message, .info)
        }
        audio.onRecovering = { [weak self] message in
            guard let self, self.isRunning else { return }
            self.show(message + " Retrying automatically; typed questions still work.", .audio)
        }
        audio.onAudioDropped = { [weak self] in
            guard let self, self.isRunning else { return }
            self.show("The device briefly fell behind and some audio was skipped. Repeat or type the question if the answer looks off.", .audio)
        }
        audio.onError = { [weak self] error in
            guard let self, self.isRunning else { return }
            self.microphoneEnabled = false
            self.show("\(error.localizedDescription) Allow microphone access in iOS Settings, then tap Enable mic. Typed questions still work.", .error)
        }
        agent.onStateChange = { [weak self] state in self?.connectionChanged(state) }
        agent.onEvent = { [weak self] event in self?.receive(event) }
        agent.onAudioGap = { [weak self] in
            guard let self else { return }
            if let current = self.notice, current.id == self.retryNoticeID {
                // Keep the retry visible; add the gap to it instead of replacing it.
                self.show(current.text + " Some earlier audio may have been missed.", .connection)
            } else {
                self.show("Some audio may have been missed while the connection recovered. Repeat or type the last question if the answer looks off.", .connection)
            }
        }
    }

    // MARK: Read-only state for the view

    var messages: [InterviewMessage] { transcript.messages }
    var latestAnswer: String { transcript.latestAnswer }
    var answeredQuestion: String { transcript.answeredQuestionDisplay }
    var latestHeard: String { transcript.latestHeardDisplay }
    var isThinking: Bool { transcript.isThinking }
    var userIsSpeaking: Bool { transcript.userIsSpeaking }
    var currentResponseLatencyMS: Double? { transcript.currentResponseLatencyMS }
    var canSendManualInput: Bool { isReady && isRunning && transcript.canSendManualInput }
    /// Ends the interviewer's turn now, or asks for an answer to a turn the
    /// model judged was not a question.
    var canAnswerNow: Bool {
        guard isReady, isRunning, !transcript.isThinking else { return false }
        return (isSpeechInProgress && audio.isCapturing) || lastTurnUnanswered
    }

    /// Someone is mid-turn: by the transcript, or by the provider's own state
    /// while the microphone is still hearing speech. The label, availability
    /// and action of Answer now all use this one signal.
    var isSpeechInProgress: Bool {
        if transcript.userIsSpeaking { return true }
        guard agent.isUserSpeaking, let loud = agent.lastLoudAudioAt else { return false }
        return loud.duration(to: .now) < .seconds(3)
    }

    var isReady: Bool { connectionState == .ready }

    var connectionLabel: String {
        switch connectionState {
        case .idle: return isStarting ? "Starting…" : "Paused"
        case .connecting: return "Connecting to Deepgram…"
        case .ready:
            if audio.isInterrupted { return "Listening paused by interruption" }
            if audio.isRecovering { return "Restarting the microphone…" }
            return audio.isCapturing ? "Listening" : "Ready for typed questions"
        case .renewing: return audio.isCapturing ? "Listening" : "Refreshing connection…"
        case .reconnecting(let attempt): return attempt > 1 ? "Reconnecting (attempt \(attempt))…" : "Reconnecting…"
        case .waitingForNetwork: return "Offline. Waiting for the network…"
        case .failed: return "Connection stopped"
        }
    }

    /// The saved-session snapshot, built only when needed (export, save).
    func snapshot() -> SavedInterview {
        let active = activeSince.map { Date().timeIntervalSince($0) } ?? 0
        return SavedInterview(
            id: id, startedAt: startedAt, configuration: configuration, messages: messages,
            durationSeconds: accumulatedActiveSeconds + active,
            firstResponseLatencyMS: transcript.firstResponseLatencyMS
        )
    }

    // MARK: Lifecycle

    func start(useMicrophone: Bool = true) async {
        guard !isRunning, !isStarting else { return }
        lifetime = UUID()
        let ticket = lifetime
        isStarting = true
        notice = nil
        microphoneEnabled = useMicrophone
        defer { if lifetime == ticket { isStarting = false } }
        let key: String
        do {
            guard let stored = try await DeepgramKeyStore.loadAsync(), !stored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                show("Add your Deepgram API key in Settings before starting.", .error)
                return
            }
            key = stored
        } catch {
            show("The Deepgram key could not be read securely. Unlock the device or save it again in Settings.", .error)
            return
        }
        guard lifetime == ticket else { return }
        if useMicrophone {
            do { try await audio.ensureMicrophonePermission() }
            catch {
                guard lifetime == ticket else { return }
                microphoneEnabled = false
                show("Microphone access is unavailable. You can still send typed questions, or enable access in iOS Settings.", .error)
            }
        }
        guard lifetime == ticket, !Task.isCancelled else { return }
        isRunning = true
        activeSince = Date()
        UIApplication.shared.isIdleTimerDisabled = true
        agent.connect(apiKey: key, settings: configuration.sessionSettings, history: transcript.agentHistory)
        // Start the microphone while the connection opens: audio is discarded
        // until Deepgram is ready, and the engine is warm when it is.
        if microphoneEnabled, isRunning { startMicrophone() }
        startClock()
    }

    /// - Parameter autoResume: true when the app pauses itself and will resume
    ///   on its own (backgrounding a text-only session); an unanswered question
    ///   is then retried after resuming.
    func pause(reason: String? = nil, autoResume: Bool = false) {
        lifetime = UUID()
        isStarting = false
        let wasRunning = isRunning
        isRunning = false
        audio.stopCapture()
        agent.stop()
        responseTimeoutTask?.cancel()
        speechTimeoutTask?.cancel()
        clockTask?.cancel()
        transcript.connectionInterrupted()
        if !autoResume { transcript.discardInterruptedTurn() } // a deliberate pause never auto-retries
        UIApplication.shared.isIdleTimerDisabled = false
        if wasRunning, let since = activeSince { accumulatedActiveSeconds += Date().timeIntervalSince(since) }
        activeSince = nil
        elapsedSeconds = accumulatedActiveSeconds
        if let reason { show(reason, .input) }
        checkpoint(immediately: true)
    }

    func finish() async {
        pause()
        checkpointTask?.cancel()
        await persistSnapshot()
    }

    /// The app moved to the background. With the microphone on, iOS keeps the
    /// app alive (background audio mode) and the interview continues, even
    /// while capture is restarting. A text-only session cannot stay connected,
    /// so it pauses and resumes on return.
    func enteredBackground() {
        guard isRunning, !microphoneEnabled || !audio.wantsListening else {
            checkpoint(immediately: true)
            return
        }
        pausedForBackground = true
        pause(reason: "Paused while the app was in the background. It resumes when you return.", autoResume: true)
    }

    func becameActive() async {
        if isRunning, microphoneEnabled { audio.resumeIfNeeded() }
        guard pausedForBackground else { return }
        pausedForBackground = false
        await start(useMicrophone: microphoneEnabled)
    }

    func setMicrophoneEnabled(_ enabled: Bool) async {
        microphoneEnabled = enabled
        microphoneToggle &+= 1
        let toggle = microphoneToggle
        guard enabled else {
            // End the open turn first so the provider transcribes what was said
            // and the speaking state clears instead of hanging until unmute.
            if isReady, isSpeechInProgress { try? await agent.forceEndTurn() }
            // A newer toggle (for example a quick undo) wins.
            guard toggle == microphoneToggle, !microphoneEnabled else { return }
            audio.stopCapture()
            return
        }
        guard isRunning else { return }
        do {
            try await audio.ensureMicrophonePermission()
            guard toggle == microphoneToggle, isRunning, microphoneEnabled else { return }
            startMicrophone()
        } catch {
            microphoneEnabled = false
            show("Microphone access is unavailable. Check iOS Settings, or use typed questions.", .error)
        }
    }

    // MARK: Manual input

    @discardableResult
    func sendQuestion(_ raw: String) async -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // The prefix only means something to the assist prompt; in practice the
        // typed text is the candidate's answer and is sent as is.
        let payload = configuration.mode == .assist ? InterviewConfiguration.typedQuestionPayload(text) : text
        return await send(text, sent: payload, kind: .question)
    }

    /// Ask for a refined version of the answer on screen.
    func requestFollowUp(_ followUp: AnswerFollowUp) async {
        guard !transcript.latestAnswer.isEmpty else { return }
        let instruction = followUp.instruction(answer: transcript.latestAnswer, question: transcript.answeredQuestion)
        _ = await send(instruction, kind: .followUp)
    }

    /// Ends the interviewer's turn now instead of waiting for end-of-turn
    /// detection, or asks for an answer the model withheld.
    func answerNow() async {
        guard canAnswerNow else { return }
        if isSpeechInProgress, audio.isCapturing {
            let ticket = lifetime
            do { try await agent.forceEndTurn() }
            catch {
                show("Could not end the turn right now. Wait a moment or type the question.", .input)
                return
            }
            // A turn with no words produces no transcript: stop showing speech.
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(3_500))
                guard let self, self.lifetime == ticket, self.transcript.userIsSpeaking else { return }
                self.transcript.speechEnded()
                self.speechSpanStartedAt = nil
            }
        } else {
            lastTurnUnanswered = false
            _ = await send(Self.answerNowInstruction, kind: .control)
        }
    }

    private func send(_ raw: String, sent: String? = nil, kind: ManualInputKind) async -> Bool {
        let text = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(DeepgramProtocol.maximumInputCharacters))
        let payload = String((sent ?? text).prefix(DeepgramProtocol.maximumInputCharacters))
        guard !text.isEmpty, canSendManualInput else { return false }
        let ticket = lifetime
        let update = transcript.beginManualInput(text, sent: payload, kind: kind, at: Date())
        apply(update)
        armResponseTimeout()
        do {
            try await agent.sendText(payload)
            return lifetime == ticket
        } catch {
            guard lifetime == ticket else { return false }
            // Never resend automatically: the provider may have received it.
            apply(transcript.cancelManualInput(messageID: update.manualMessageID))
            if kind.isVisible {
                rejectedQuestion = text
                show(isReady
                     ? "That question could not be confirmed. It is back in the text box; send it again if no answer appears."
                     : "The connection is recovering. Your question is back in the text box; send it when Ready.", .input)
            }
            return false
        }
    }

    // MARK: Agent callbacks

    private func connectionChanged(_ state: AgentConnectionState) {
        let previous = connectionState
        connectionState = state
        switch state {
        case .ready:
            guard isRunning else { return }
            if microphoneEnabled {
                if audio.isInterrupted || (audio.wantsListening && !audio.isCapturing) {
                    audio.resumeIfNeeded()
                } else if !audio.isCapturing {
                    startMicrophone()
                }
            }
            if notice?.kind == .connection, previous != .renewing { show("Reconnected.", .info) }
            if let turn = transcript.takeInterruptedTurn() {
                retry(turn)
            } else {
                startPracticeIfNeeded()
            }
        case .renewing:
            break // Seamless: capture continues and audio is handed to the new connection.
        case .connecting, .reconnecting, .waitingForNetwork:
            // Nothing in flight will complete on the old connection. Capture keeps
            // running so the microphone does not churn on every reconnect.
            responseTimeoutTask?.cancel()
            speechTimeoutTask?.cancel()
            transcript.connectionInterrupted()
        case .failed(let message):
            audio.stopCapture()
            isRunning = false
            isStarting = false
            responseTimeoutTask?.cancel()
            speechTimeoutTask?.cancel()
            clockTask?.cancel()
            transcript.connectionInterrupted()
            transcript.discardInterruptedTurn()
            if let since = activeSince { accumulatedActiveSeconds += Date().timeIntervalSince(since) }
            activeSince = nil
            show(message, .error)
            UIApplication.shared.isIdleTimerDisabled = false
            checkpoint(immediately: true)
        case .idle:
            break
        }
    }

    private func receive(_ event: AgentEvent) {
        guard isRunning else { return }
        if case .warning(let message) = event { show(message, .connection) }
        let update = transcript.apply(event, at: Date())
        if case .inputRejected(let message) = event {
            switch update.rejectedKind {
            case .question?, nil: show(message, .input)
            case .followUp?:
                show(configuration.mode == .practice
                     ? "Deepgram was busy. Ask the interviewer to repeat if the reply does not appear."
                     : "Deepgram was busy and did not rewrite the answer. Try again in a moment.", .input)
            case .control?:
                if configuration.mode == .assist {
                    lastTurnUnanswered = true
                    show("Deepgram was busy and did not answer. Tap Answer last question.", .input)
                }
            }
        }
        apply(update)
        if transcript.isThinking { armResponseTimeout() } else { responseTimeoutTask?.cancel() }
        if transcript.userIsSpeaking {
            // The span runs from the first unconfirmed speech until a transcript.
            armSpeechTimeout()
        } else {
            speechTimeoutTask?.cancel()
            speechSpanStartedAt = nil
        }
    }

    private func apply(_ update: TranscriptUpdate) {
        if update.historyChanged { agent.updateHistory(transcript.agentHistory) }
        if update.answerStarted {
            answerRevision &+= 1
            lastTurnUnanswered = false
            let first = transcript.latestAnswer.prefix(200)
            announcement = configuration.mode == .practice ? "Interviewer: \(first)" : "Suggestion: \(first)"
        }
        if update.heardWithoutAnswer { lastTurnUnanswered = true }
        if let rejected = update.rejectedInput { rejectedQuestion = rejected }
        if update.heardWithoutAnswer {
            // The marker answered a hidden request: say so instead of staying silent.
            switch update.rejectedKind {
            case .followUp? where configuration.mode == .assist:
                show("Deepgram did not rewrite the answer. Try again once the current turn finishes.", .input)
            case .control? where configuration.mode == .assist:
                show("The model did not treat the last turn as a question. Type the question to get an answer.", .input)
            default:
                break
            }
        }
        if update.rejectedKind == .control, configuration.mode == .practice, !transcript.hasAssistantMessage {
            startPracticeIfNeeded()
        }
        if let typed = update.unansweredTypedQuestion, !resentTypedQuestions.contains(typed) {
            // The model took a typed question for chatter. Ask for it explicitly, once.
            resentTypedQuestions.insert(typed)
            Task { [weak self] in
                _ = await self?.send("Write the suggested answer to this question the candidate typed: \(typed)", kind: .control)
            }
        }
        if update.needsCheckpoint { checkpoint() }
    }

    /// Asks once, on the new connection, for what the dropped one never finished.
    private func retry(_ turn: InterruptedTurn) {
        let practice = configuration.mode == .practice
        let text: String
        let kind: ManualInputKind
        switch (turn.reason, turn.hiddenRequest) {
        case (.unanswered, let request?):
            text = request
            kind = turn.hiddenKind ?? .control
        case (.unanswered, nil):
            text = Self.retryInstruction
            kind = .control
        case (.cutOff, let request?):
            text = Self.cutOffPrefix + request
            kind = turn.hiddenKind ?? .followUp
        case (.cutOff, nil):
            text = Self.cutOffInstruction
            kind = .followUp
        }
        let message: String
        switch turn.reason {
        case .unanswered where turn.question.isEmpty:
            message = "Reconnected. Sending the last request again."
        case .unanswered:
            message = practice ? "Reconnected. Asking the interviewer again." : "Reconnected. Retrying the last question: \(turn.question.suffix(80))"
        case .cutOff:
            message = practice ? "Reconnected. The interviewer's reply was cut off, so it is being sent again." : "Reconnected. The answer was cut off, so it is being written again."
        }
        show(message, .info)
        retryNoticeID = notice?.id
        Task { [weak self] in _ = await self?.send(text, kind: kind) }
    }

    private func startPracticeIfNeeded() {
        guard configuration.mode == .practice, isReady, !transcript.hasAssistantMessage,
              practiceStartAttempts < Self.maximumPracticeStartAttempts, canSendManualInput else { return }
        practiceStartAttempts += 1
        Task { [weak self] in
            guard let self else { return }
            let sent = await self.send(Self.practiceStartInstruction, kind: .control)
            if !sent, self.practiceStartAttempts >= Self.maximumPracticeStartAttempts {
                self.show("The practice interview did not start. Type \"Start\" or ask for the first question.", .input)
            }
        }
    }

    private func startMicrophone() {
        do { try audio.startCapture() }
        catch {
            microphoneEnabled = false
            show("Microphone capture could not start. Check iOS permissions and your audio input, then tap Enable mic, or use typed questions.", .error)
        }
    }

    private func show(_ text: String, _ kind: SessionNotice.Kind) {
        let next = SessionNotice(text: text, kind: kind)
        notice = next
        noticeTask?.cancel()
        guard let lifetime = next.expiresAfter else { return }
        noticeTask = Task { [weak self] in
            do { try await Task.sleep(for: lifetime) } catch { return }
            guard let self, self.notice?.id == next.id else { return }
            self.notice = nil
        }
    }

    /// Soft deadline: clears the spinner if the provider goes quiet mid-response.
    private func armResponseTimeout() {
        responseTimeoutTask?.cancel()
        let ticket = lifetime
        responseTimeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.responseQuietTimeout) } catch { return }
            guard let self, self.lifetime == ticket, self.isRunning, self.transcript.isThinking else { return }
            // No text at all: offer the one-tap retry while the watchdog decides
            // whether the connection is dead.
            let followUp = self.transcript.isAwaitingFollowUp
            if self.transcript.responseTimedOut(), self.configuration.mode == .assist { self.lastTurnUnanswered = true }
            if followUp { self.show("The rewrite is taking longer than usual. The answer above is unchanged.", .info) }
        }
    }

    private func armSpeechTimeout() {
        speechTimeoutTask?.cancel()
        if speechSpanStartedAt == nil { speechSpanStartedAt = Date() }
        let ticket = lifetime
        speechTimeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.speechQuietTimeout) } catch { return }
            guard let self, self.lifetime == ticket, self.isRunning, self.transcript.userIsSpeaking else { return }
            // A long question keeps the microphone loud; only silence ends it,
            // and steady room noise cannot hold input disabled forever.
            let span = self.speechSpanStartedAt.map { Date().timeIntervalSince($0) } ?? 0
            if self.audio.isCapturing, span < Self.maximumSpeechSpan, let loud = self.agent.lastLoudAudioAt,
               loud.duration(to: .now) < .seconds(2) {
                self.armSpeechTimeout()
                return
            }
            self.speechSpanStartedAt = nil
            self.transcript.speechEnded()
        }
    }

    private func startClock() {
        clockTask?.cancel()
        clockTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self else { return }
                let current = self.activeSince.map { Date().timeIntervalSince($0) } ?? 0
                self.elapsedSeconds = self.accumulatedActiveSeconds + current
            }
        }
    }

    // MARK: Persistence

    private func checkpoint(immediately: Bool = false) {
        checkpointTask?.cancel()
        checkpointTask = Task { [weak self] in
            if !immediately {
                do { try await Task.sleep(for: Self.checkpointDelay) } catch { return }
            }
            await self?.persistSnapshot()
        }
    }

    private func persistSnapshot() async {
        guard !messages.isEmpty else { return }
        do {
            try await store.saveSession(snapshot())
            saveError = nil
        } catch {
            saveError = "This session could not be saved on the device. Export the transcript before closing."
        }
    }
}
