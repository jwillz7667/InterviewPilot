import Foundation

/// What the model returns when the latest speech needs no suggestion: the
/// candidate talking, acknowledgements or small talk, or an unusable fragment.
/// One microphone hears both people, so the model decides from the content.
nonisolated enum ListeningMarker {
    static let token = "[[LISTENING]]"

    /// True for the marker in any spacing, case or bracket form, or for a
    /// fragment of it when a provider splits the response ("[[LISTEN", "ING]]").
    /// A real suggestion is never the single word "listening".
    static func matches(_ text: String) -> Bool {
        let compact = text.uppercased().filter { !$0.isWhitespace }
        guard !compact.isEmpty else { return false }
        if compact.hasPrefix("[[LISTENING") { return true }
        let letters = compact.filter(\.isLetter)
        if letters == "LISTENING", compact.count <= 16 { return true }
        // Only brackets: the opening of a split marker. No answer starts with "[[".
        if letters.isEmpty, compact.allSatisfy({ $0 == "[" }) { return true }
        return compact.count >= 3 && token.hasPrefix(compact)
    }

    /// Removes a marker appended to the end of real answer text.
    static func strippingTrailingMarker(_ text: String) -> String {
        guard let range = text.range(of: "[[", options: .backwards),
              matches(String(text[range.lowerBound...])) else { return text }
        return String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
    }
}

/// How a manually sent message appears in the conversation.
nonisolated enum ManualInputKind: Equatable, Sendable {
    /// Typed question: shown as input and answered.
    case question
    /// Refinement of the current answer (shorter, add an example). Hidden from
    /// the transcript; the new answer stays attached to the same question.
    case followUp
    /// Instruction to the model (practice start, retry after a drop).
    case control

    var isVisible: Bool { self == .question }
}

/// Changes the owner must act on after an event.
nonisolated struct TranscriptUpdate: Equatable, Sendable {
    var historyChanged = false
    var needsCheckpoint = false
    /// The first text of a new suggestion arrived (UI may give feedback).
    var answerStarted = false
    /// The speech was not a question; the visible answer was kept.
    var heardWithoutAnswer = false
    /// Manual text the provider refused, to restore into the input field.
    var rejectedInput: String?
    /// Which kind of manual input was refused, so the notice can fit it.
    var rejectedKind: ManualInputKind?
    /// A typed question received the listening marker; the owner should ask
    /// for the answer explicitly.
    var unansweredTypedQuestion: String?
    /// The visible message created for a manual input, for cancellation.
    var manualMessageID: UUID?
}

/// Pure conversation state for one live interview. It is deterministic and
/// clock-injected so long multi-turn sessions can be tested without a device.
nonisolated struct LiveTranscript: Equatable, Sendable {
    /// How long a sent manual message waits for its transcript echo.
    static let manualEchoWindow: TimeInterval = 15
    /// Messages kept for display and saving. A 90-minute interview uses a few
    /// hundred; this only guards memory in pathological sessions. Provider
    /// history is bounded separately by `DeepgramProtocol.contextPlan`.
    static let maximumMessages = 10_000
    /// Speech that resumes within this time of the previous transcript, before
    /// any answer, continues the same question.
    static let questionContinuationWindow: TimeInterval = 2
    static let maximumQuestionCharacters = 400
    static let questionDisplayCharacters = 220

    private(set) var messages: [InterviewMessage] = []
    /// Most recent speech or typed text that was heard.
    private(set) var latestHeard = ""
    /// The suggestion on screen and the question it answers.
    private(set) var latestAnswer = ""
    private(set) var answeredQuestion = ""
    private(set) var isThinking = false
    private(set) var userIsSpeaking = false
    private(set) var currentResponseLatencyMS: Double?
    private(set) var firstResponseLatencyMS: Double?
    private(set) var listeningTurns = 0

    private var responseStartedAt: Date?
    private var currentAnswerID: UUID?
    private var turnQuestion = ""
    private var suppressingResponse = false
    /// A turn was heard but neither an answer nor the marker has arrived yet.
    private var turnAwaitingAnswer = false
    /// The open turn was started by a typed question (never candidate speech).
    private var turnTypedQuestion: String?
    private var speechStartedAt: Date?
    private var lastTranscriptAt: Date?
    private var pending: Pending?
    /// A heard question whose answer was lost to a dropped connection.
    private var interruptedTurn: String?
    private var retriedTurn: String?

    private struct Pending: Equatable, Sendable {
        let sent: String
        let kind: ManualInputKind
        let sentAt: Date
        let messageID: UUID?
    }

    init(messages: [InterviewMessage] = []) {
        self.messages = messages
        if let lastAnswer = messages.last(where: { $0.role == .assistant }) {
            latestAnswer = lastAnswer.content
        }
        if let lastQuestion = messages.last(where: { $0.role == .user }) {
            latestHeard = lastQuestion.content
            answeredQuestion = lastQuestion.content
        }
    }

    /// True when a new manual message may be sent.
    var canSendManualInput: Bool { !isThinking && !userIsSpeaking }

    var hasAssistantMessage: Bool { messages.contains { $0.role == .assistant } }

    /// The end of the answered question, which is the part that matters when
    /// a long question or a merged turn does not fit on screen.
    var answeredQuestionDisplay: String { Self.tail(answeredQuestion, Self.questionDisplayCharacters) }
    var latestHeardDisplay: String { Self.tail(latestHeard, Self.questionDisplayCharacters) }

    /// Provider history derived from the visible conversation. The provider
    /// layer merges, bounds and summarizes it.
    var agentHistory: [AgentHistoryMessage] {
        messages.suffix(400).map {
            AgentHistoryMessage(role: $0.role == .user ? .user : .assistant, content: $0.content)
        }
    }

    // MARK: Manual input

    /// Record a manual message just before it is sent. `sent` is the exact text
    /// sent to the provider when it differs from what the transcript shows.
    mutating func beginManualInput(_ raw: String, sent: String? = nil, kind: ManualInputKind, at now: Date) -> TranscriptUpdate {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var update = TranscriptUpdate()
        guard !text.isEmpty else { return update }
        var messageID: UUID?
        if kind.isVisible {
            let message = InterviewMessage(role: .user, content: text, timestamp: now)
            messageID = message.id
            append(message)
            latestHeard = text
            update.historyChanged = true
            update.needsCheckpoint = true
        }
        update.manualMessageID = messageID
        pending = Pending(sent: (sent ?? text).trimmingCharacters(in: .whitespacesAndNewlines),
                          kind: kind, sentAt: now, messageID: messageID)
        interruptedTurn = nil
        let question: String
        switch kind {
        case .question: question = text
        case .followUp: question = answeredQuestion
        case .control: question = turnQuestion
        }
        beginResponse(at: now, question: question)
        turnTypedQuestion = kind == .question ? text : nil
        return update
    }

    /// A send failed locally; undo the optimistic state. Removal is by ID, so
    /// it works even after a reconnect cleared the pending echo.
    mutating func cancelManualInput(messageID: UUID?) -> TranscriptUpdate {
        var update = TranscriptUpdate()
        if let messageID, let index = messages.lastIndex(where: { $0.id == messageID }) {
            messages.remove(at: index)
            update.historyChanged = true
            update.needsCheckpoint = true
        }
        pending = nil
        isThinking = false
        turnAwaitingAnswer = false
        turnTypedQuestion = nil
        responseStartedAt = nil
        return update
    }

    // MARK: Provider events

    mutating func apply(_ event: AgentEvent, at now: Date) -> TranscriptUpdate {
        var update = TranscriptUpdate()
        switch event {
        case .userStartedSpeaking:
            userIsSpeaking = true
            speechStartedAt = now
            interruptedTurn = nil
            // Keep the last useful answer visible while new speech arrives.
            isThinking = false
            responseStartedAt = nil

        case .userTranscript(let raw):
            userIsSpeaking = false
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return update }
            if let pending, Self.isEcho(of: pending.sent, text), now.timeIntervalSince(pending.sentAt) < Self.manualEchoWindow {
                // The provider echoes injected text as a user transcript.
                self.pending = nil
                return update
            }
            pending = nil
            interruptedTurn = nil
            append(InterviewMessage(role: .user, content: text, timestamp: now))
            let question: String
            if continuesOpenQuestion(at: now), (turnQuestion.count + text.count) < Self.maximumQuestionCharacters {
                question = turnQuestion + " " + text
            } else {
                question = text
            }
            latestHeard = question
            lastTranscriptAt = now
            beginResponse(at: now, question: question)
            turnTypedQuestion = nil
            update.historyChanged = true
            update.needsCheckpoint = true

        case .thinking:
            // Never opens a turn: only a transcript or a manual input does.
            if turnAwaitingAnswer, !isThinking, !suppressingResponse {
                isThinking = true
                if responseStartedAt == nil { responseStartedAt = now }
            }

        case .assistantText(let raw):
            userIsSpeaking = false
            var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return update }
            if suppressingResponse { return update }
            if currentAnswerID == nil, ListeningMarker.matches(text) {
                if pending?.kind == .followUp || pending?.kind == .control {
                    update.rejectedKind = pending?.kind
                } else if let typed = turnTypedQuestion {
                    update.unansweredTypedQuestion = typed
                }
                // Not a question: keep the visible answer and stop the spinner.
                suppressingResponse = true
                turnAwaitingAnswer = false
                turnTypedQuestion = nil
                isThinking = false
                responseStartedAt = nil
                pending = nil
                listeningTurns += 1
                update.heardWithoutAnswer = true
                return update
            }
            text = ListeningMarker.strippingTrailingMarker(text)
            guard !text.isEmpty else { return update }
            pending = nil
            turnAwaitingAnswer = false
            turnTypedQuestion = nil
            interruptedTurn = nil
            if currentAnswerID == nil {
                if let start = responseStartedAt {
                    let measured = max(0, now.timeIntervalSince(start) * 1_000)
                    currentResponseLatencyMS = measured
                    if firstResponseLatencyMS == nil { firstResponseLatencyMS = measured }
                }
                let message = InterviewMessage(role: .assistant, content: text, timestamp: now)
                currentAnswerID = message.id
                append(message)
                latestAnswer = text
                answeredQuestion = turnQuestion
                update.answerStarted = true
            } else if let index = messages.lastIndex(where: { $0.id == currentAnswerID }) {
                // Statements arrive in pieces; show each one as soon as it lands.
                messages[index].content += " " + text
                latestAnswer = messages[index].content
            } else {
                let message = InterviewMessage(role: .assistant, content: text, timestamp: now)
                currentAnswerID = message.id
                append(message)
                latestAnswer = text
            }
            // Text is streaming; the response ends at AgentAudioDone or the soft timeout.
            isThinking = true
            responseStartedAt = nil
            update.historyChanged = true
            update.needsCheckpoint = true

        case .responseFinished:
            isThinking = false
            responseStartedAt = nil
            update.needsCheckpoint = currentAnswerID != nil

        case .inputRejected:
            if let pending {
                update.rejectedKind = pending.kind
                if pending.kind.isVisible { update.rejectedInput = Self.visibleText(of: pending, in: messages) }
                if let id = pending.messageID, let index = messages.lastIndex(where: { $0.id == id }) {
                    messages.remove(at: index)
                    update.historyChanged = true
                    update.needsCheckpoint = true
                }
            }
            pending = nil
            turnAwaitingAnswer = false
            turnTypedQuestion = nil
            isThinking = false
            responseStartedAt = nil

        case .latency, .warning:
            break
        }
        return update
    }

    /// The response stalled or ended without a completion event. Clear the
    /// spinner without discarding text; the connection layer handles recovery.
    mutating func responseTimedOut() {
        isThinking = false
        responseStartedAt = nil
        turnAwaitingAnswer = false
    }

    /// Speech began but no transcript followed (noise, a muted mic, a false
    /// start). The provider has no open turn worth waiting for.
    mutating func speechEnded() {
        userIsSpeaking = false
    }

    /// The connection is being replaced. Nothing in flight will complete.
    /// A heard question that had not been answered is remembered so the owner
    /// can ask for it once on the next connection.
    mutating func connectionInterrupted() {
        if turnAwaitingAnswer, currentAnswerID == nil, !suppressingResponse, !turnQuestion.isEmpty,
           retriedTurn != turnQuestion {
            interruptedTurn = turnQuestion
        }
        isThinking = false
        userIsSpeaking = false
        responseStartedAt = nil
        currentAnswerID = nil
        suppressingResponse = false
        turnAwaitingAnswer = false
        pending = nil
    }

    /// Returns the interrupted question once, if it should be retried now.
    mutating func takeInterruptedTurn() -> String? {
        guard let turn = interruptedTurn, canSendManualInput else { return nil }
        interruptedTurn = nil
        retriedTurn = turn
        return turn
    }

    // MARK: Private

    private func continuesOpenQuestion(at now: Date) -> Bool {
        guard turnAwaitingAnswer, !turnQuestion.isEmpty, turnTypedQuestion == nil,
              let previous = lastTranscriptAt else { return false }
        let resumedAt = speechStartedAt.map { max($0, previous) } ?? now
        return resumedAt.timeIntervalSince(previous) <= Self.questionContinuationWindow
    }

    private mutating func beginResponse(at now: Date, question: String) {
        currentAnswerID = nil
        suppressingResponse = false
        turnAwaitingAnswer = true
        turnQuestion = question
        responseStartedAt = now
        currentResponseLatencyMS = nil
        isThinking = true
    }

    private mutating func append(_ message: InterviewMessage) {
        messages.append(message)
        if messages.count > Self.maximumMessages {
            messages.removeFirst(messages.count - Self.maximumMessages)
        }
    }

    private static func visibleText(of pending: Pending, in messages: [InterviewMessage]) -> String {
        if let id = pending.messageID, let message = messages.last(where: { $0.id == id }) { return message.content }
        return pending.sent
    }

    private static func tail(_ text: String, _ limit: Int) -> String {
        guard text.count > limit else { return text }
        return "…" + String(text.suffix(limit - 1)).trimmingCharacters(in: .whitespaces)
    }

    /// Providers may normalize whitespace or punctuation in echoed text.
    private static func isEcho(of sent: String, _ received: String) -> Bool {
        func normalized(_ text: String) -> String {
            String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        }
        let left = normalized(sent), right = normalized(received)
        return !left.isEmpty && left == right
    }
}
