import Foundation
import XCTest
@testable import InterviewPilotCore

final class LiveTranscriptTests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    private func tick(_ seconds: TimeInterval = 0.2) -> Date {
        clock = clock.addingTimeInterval(seconds)
        return clock
    }

    @discardableResult
    private func apply(_ transcript: inout LiveTranscript, _ events: [AgentEvent]) -> [TranscriptUpdate] {
        events.map { transcript.apply($0, at: tick()) }
    }

    private func questionAndAnswer(_ transcript: inout LiveTranscript, question: String, parts: [String], finish: Bool = true) {
        var events: [AgentEvent] = [.userStartedSpeaking, .userTranscript(question), .thinking]
        events += parts.map { .assistantText($0) }
        if finish { events.append(.responseFinished) }
        apply(&transcript, events)
    }

    func testSixtyTurnInterviewNeverGetsStuck() {
        var transcript = LiveTranscript()
        for turn in 1...60 {
            questionAndAnswer(&transcript, question: "Question \(turn)?", parts: ["Answer \(turn) first.", "Then more."])
            XCTAssertFalse(transcript.isThinking, "turn \(turn)")
            XCTAssertFalse(transcript.userIsSpeaking, "turn \(turn)")
            XCTAssertTrue(transcript.canSendManualInput, "turn \(turn)")
            XCTAssertEqual(transcript.latestAnswer, "Answer \(turn) first. Then more.")
            XCTAssertEqual(transcript.answeredQuestion, "Question \(turn)?")
        }
        XCTAssertEqual(transcript.messages.count, 120)
        XCTAssertEqual(transcript.messages.filter { $0.role == .assistant }.count, 60)
        let bounded = DeepgramProtocol.boundedHistory(transcript.agentHistory)
        XCTAssertLessThanOrEqual(bounded.count, DeepgramProtocol.maximumHistoryMessages)
        XCTAssertEqual(bounded.last?.content, "Answer 60 first. Then more.")
    }

    func testCandidateSpeechKeepsTheVisibleAnswer() {
        var transcript = LiveTranscript()
        questionAndAnswer(&transcript, question: "Tell me about a hard project.", parts: ["I led the billing migration."])
        let updates = apply(&transcript, [
            .userStartedSpeaking,
            .userTranscript("So I led the billing migration and it went well."),
            .thinking,
            .assistantText(ListeningMarker.token),
            .responseFinished
        ])
        XCTAssertTrue(updates.contains { $0.heardWithoutAnswer })
        XCTAssertFalse(updates.contains { $0.answerStarted })
        XCTAssertEqual(transcript.latestAnswer, "I led the billing migration.")
        XCTAssertEqual(transcript.answeredQuestion, "Tell me about a hard project.")
        XCTAssertEqual(transcript.latestHeard, "So I led the billing migration and it went well.")
        XCTAssertFalse(transcript.isThinking)
        XCTAssertFalse(transcript.messages.contains { $0.content.contains("LISTENING") })
        XCTAssertEqual(transcript.listeningTurns, 1)

        // The next real question still gets a fresh answer.
        questionAndAnswer(&transcript, question: "Why this company?", parts: ["Because of the mission."])
        XCTAssertEqual(transcript.latestAnswer, "Because of the mission.")
        XCTAssertEqual(transcript.answeredQuestion, "Why this company?")
    }

    func testSplitOrSpacedMarkerIsStillSuppressed() {
        XCTAssertTrue(ListeningMarker.matches("[[LISTENING]]"))
        XCTAssertTrue(ListeningMarker.matches(" [[ listening ]] "))
        XCTAssertTrue(ListeningMarker.matches("[[LISTEN"))
        XCTAssertFalse(ListeningMarker.matches("I was listening to customers."))
        XCTAssertTrue(ListeningMarker.matches("["), "a lone bracket opens a split marker; no answer starts with one")
        XCTAssertTrue(ListeningMarker.matches("LISTENING"))
        XCTAssertTrue(ListeningMarker.matches("[LISTENING]"))
        XCTAssertFalse(ListeningMarker.matches("Listening carefully to customers is how I start."))
        XCTAssertEqual(ListeningMarker.strippingTrailingMarker("I would shard by tenant. [[LISTENING]]"), "I would shard by tenant.")
        XCTAssertEqual(ListeningMarker.strippingTrailingMarker("Use arrays[[0]] carefully."), "Use arrays[[0]] carefully.")
        var transcript = LiveTranscript()
        questionAndAnswer(&transcript, question: "Any questions for us?", parts: ["Yes, how do teams plan work?"])
        apply(&transcript, [.userTranscript("Great, thanks."), .assistantText("[[LISTEN"), .assistantText("ING]]")])
        XCTAssertEqual(transcript.latestAnswer, "Yes, how do teams plan work?")
        XCTAssertEqual(transcript.messages.filter { $0.role == .assistant }.count, 1)
    }

    func testInterruptedAnswerIsReplacedByTheNextQuestionsAnswer() {
        var transcript = LiveTranscript()
        questionAndAnswer(&transcript, question: "Describe your stack.", parts: ["I mostly use Swift."], finish: false)
        XCTAssertTrue(transcript.isThinking)
        // The interviewer interrupts; no AgentAudioDone ever arrives for the first answer.
        apply(&transcript, [.userStartedSpeaking])
        XCTAssertFalse(transcript.isThinking)
        XCTAssertEqual(transcript.latestAnswer, "I mostly use Swift.", "keep the last useful text while speech arrives")
        questionAndAnswer(&transcript, question: "And testing?", parts: ["XCTest and UI tests."])
        XCTAssertEqual(transcript.latestAnswer, "XCTest and UI tests.")
        XCTAssertEqual(transcript.answeredQuestion, "And testing?")
        XCTAssertEqual(transcript.messages.filter { $0.role == .assistant }.map(\.content),
                       ["I mostly use Swift.", "XCTest and UI tests."])
    }

    func testQuestionSplitByAPauseIsShownAsOneQuestion() {
        var transcript = LiveTranscript()
        apply(&transcript, [
            .userStartedSpeaking, .userTranscript("So imagine the service is slow,"),
            .userStartedSpeaking, .userTranscript("how would you find the bottleneck?"),
            .assistantText("I would start with traces."), .responseFinished
        ])
        XCTAssertEqual(transcript.answeredQuestion, "So imagine the service is slow, how would you find the bottleneck?")
        XCTAssertEqual(transcript.latestAnswer, "I would start with traces.")
    }

    func testTypedQuestionEchoIsNotDuplicatedAndRejectionRestoresText() {
        var transcript = LiveTranscript()
        let begin = transcript.beginManualInput("What is your notice period?", kind: .question, at: tick())
        XCTAssertTrue(begin.historyChanged)
        XCTAssertFalse(transcript.canSendManualInput)
        apply(&transcript, [.userTranscript("what is your notice period"), .assistantText("Two weeks."), .responseFinished])
        XCTAssertEqual(transcript.messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(transcript.answeredQuestion, "What is your notice period?")

        _ = transcript.beginManualInput("Salary expectations?", kind: .question, at: tick())
        let rejected = transcript.apply(.inputRejected("refused"), at: tick())
        XCTAssertEqual(rejected.rejectedInput, "Salary expectations?")
        XCTAssertEqual(transcript.messages.count, 2)
        XCTAssertTrue(transcript.canSendManualInput)

        let begun = transcript.beginManualInput("Remote policy?", kind: .question, at: tick())
        transcript.connectionInterrupted() // the send failed because the connection dropped
        _ = transcript.cancelManualInput(messageID: begun.manualMessageID)
        XCTAssertEqual(transcript.messages.count, 2)
        XCTAssertTrue(transcript.canSendManualInput)
    }

    func testFollowUpRefinesTheSameQuestionWithoutTranscriptNoise() {
        var transcript = LiveTranscript()
        questionAndAnswer(&transcript, question: "Tell me about yourself.", parts: ["A long answer."])
        let instruction = AnswerFollowUp.shorter.instruction(answer: transcript.latestAnswer, question: transcript.answeredQuestion)
        _ = transcript.beginManualInput(instruction, kind: .followUp, at: tick())
        apply(&transcript, [.userTranscript(instruction), .assistantText("A short answer."), .responseFinished])
        XCTAssertEqual(transcript.latestAnswer, "A short answer.")
        XCTAssertEqual(transcript.answeredQuestion, "Tell me about yourself.")
        XCTAssertFalse(transcript.messages.contains { $0.content == instruction })
        XCTAssertEqual(transcript.messages.map(\.role), [.user, .assistant, .assistant])
    }

    func testHiddenControlPromptStartsPracticeWithoutAppearingAsInput() {
        var transcript = LiveTranscript()
        let instruction = "Start the practice interview with one role-specific question."
        _ = transcript.beginManualInput(instruction, kind: .control, at: tick())
        apply(&transcript, [.userTranscript(instruction), .assistantText("Tell me about a recent project."), .responseFinished])
        XCTAssertEqual(transcript.messages.map(\.role), [.assistant])
        XCTAssertEqual(transcript.latestAnswer, "Tell me about a recent project.")
    }

    func testMissingCompletionEventClearsOnTimeoutAndNextTurnWorks() {
        var transcript = LiveTranscript()
        questionAndAnswer(&transcript, question: "First?", parts: ["One."], finish: false)
        XCTAssertFalse(transcript.canSendManualInput)
        transcript.responseTimedOut()
        XCTAssertTrue(transcript.canSendManualInput)
        questionAndAnswer(&transcript, question: "Second?", parts: ["Two."])
        XCTAssertEqual(transcript.latestAnswer, "Two.")
        XCTAssertEqual(transcript.answeredQuestion, "Second?")
    }

    func testReconnectMidAnswerStartsANewAnswerAfterwards() {
        var transcript = LiveTranscript()
        questionAndAnswer(&transcript, question: "Strengths?", parts: ["Clear communication"], finish: false)
        transcript.connectionInterrupted()
        XCTAssertFalse(transcript.isThinking)
        apply(&transcript, [.assistantText("Late text from a new response.")])
        XCTAssertEqual(transcript.messages.filter { $0.role == .assistant }.count, 2)
    }

    func testLatencyIsMeasuredFromTheHeardQuestion() {
        var transcript = LiveTranscript()
        _ = transcript.apply(.userTranscript("Ready?"), at: tick())
        _ = transcript.apply(.assistantText("Yes."), at: tick(0.8))
        XCTAssertEqual(transcript.currentResponseLatencyMS ?? 0, 800, accuracy: 1)
        XCTAssertEqual(transcript.firstResponseLatencyMS ?? 0, 800, accuracy: 1)
    }

    func testMessageBufferIsBounded() {
        var transcript = LiveTranscript()
        for turn in 0..<(LiveTranscript.maximumMessages / 2 + 10) {
            questionAndAnswer(&transcript, question: "Q\(turn)", parts: ["A\(turn)"])
        }
        XCTAssertEqual(transcript.messages.count, LiveTranscript.maximumMessages)
        XCTAssertEqual(transcript.messages.last?.content, "A\(LiveTranscript.maximumMessages / 2 + 9)")
    }

    func testRestoringFromSavedMessagesShowsTheLastAnswer() {
        let saved = [InterviewMessage(role: .user, content: "Q"), InterviewMessage(role: .assistant, content: "A")]
        let transcript = LiveTranscript(messages: saved)
        XCTAssertEqual(transcript.latestAnswer, "A")
        XCTAssertEqual(transcript.answeredQuestion, "Q")
        XCTAssertEqual(transcript.agentHistory.map(\.role), [.user, .assistant])
    }
}


extension LiveTranscriptTests {
    func testCandidateFillerAfterAQuestionStillGetsTheAnswer() {
        // The model now answers the pending question even after filler; the
        // transcript must accept that answer for the original question.
        var transcript = LiveTranscript()
        apply(&transcript, [.userStartedSpeaking, .userTranscript("How would you design a rate limiter?")])
        apply(&transcript, [.userStartedSpeaking])
        clock = clock.addingTimeInterval(4)
        apply(&transcript, [.userTranscript("Sure, great question."), .assistantText("I would use a token bucket."), .responseFinished])
        XCTAssertEqual(transcript.latestAnswer, "I would use a token bucket.")
        XCTAssertTrue(transcript.answeredQuestion.contains("rate limiter"), "filler that follows at once stays with the question it follows")
    }

    func testTypedQuestionThatGetsTheMarkerIsReported() {
        var transcript = LiveTranscript()
        let sent = InterviewConfiguration.typedQuestionPayload("Notice period?")
        _ = transcript.beginManualInput("Notice period?", sent: sent, kind: .question, at: tick())
        apply(&transcript, [.userTranscript(sent)])
        XCTAssertEqual(transcript.messages.count, 1, "the echo of the prefixed text is matched")
        let update = transcript.apply(.assistantText(ListeningMarker.token), at: tick())
        XCTAssertEqual(update.unansweredTypedQuestion, "Notice period?")
    }

    func testFollowUpThatGetsTheMarkerIsReportedAsRejected() {
        var transcript = LiveTranscript()
        questionAndAnswer(&transcript, question: "Q?", parts: ["A."])
        _ = transcript.beginManualInput("rewrite", kind: .followUp, at: tick())
        let update = transcript.apply(.assistantText(ListeningMarker.token), at: tick())
        XCTAssertEqual(update.rejectedKind, .followUp)
        XCTAssertEqual(transcript.latestAnswer, "A.")
    }

    func testLongCandidateMonologueIsNotMergedIntoTheNextQuestion() {
        var transcript = LiveTranscript()
        apply(&transcript, [.userStartedSpeaking, .userTranscript("So in my last role I owned the payments platform end to end.")])
        clock = clock.addingTimeInterval(5) // the marker reply was cancelled by barge-in
        apply(&transcript, [.userStartedSpeaking, .userTranscript("What metrics did you track?"), .assistantText("Latency and error rate."), .responseFinished])
        XCTAssertEqual(transcript.answeredQuestion, "What metrics did you track?")
    }

    func testDisplayShowsTheEndOfALongQuestion() {
        var transcript = LiveTranscript()
        let long = String(repeating: "context ", count: 60) + "so how would you shard it?"
        questionAndAnswer(&transcript, question: long, parts: ["By tenant."])
        XCTAssertTrue(transcript.answeredQuestionDisplay.hasPrefix("…"))
        XCTAssertTrue(transcript.answeredQuestionDisplay.hasSuffix("so how would you shard it?"))
        XCTAssertLessThanOrEqual(transcript.answeredQuestionDisplay.count, LiveTranscript.questionDisplayCharacters)
    }

    func testThinkingNeverOpensATurn() {
        var transcript = LiveTranscript()
        questionAndAnswer(&transcript, question: "Q1?", parts: ["A1."])
        apply(&transcript, [.thinking])
        XCTAssertFalse(transcript.isThinking)
        XCTAssertTrue(transcript.canSendManualInput)
    }

    func testQuestionInterruptedByADropIsOfferedForOneRetry() {
        var transcript = LiveTranscript()
        apply(&transcript, [.userStartedSpeaking, .userTranscript("Why are you leaving?")])
        transcript.connectionInterrupted()
        XCTAssertEqual(transcript.takeInterruptedTurn(), .unanswered("Why are you leaving?"))
        XCTAssertNil(transcript.takeInterruptedTurn(), "only once")
        _ = transcript.beginManualInput("retry", kind: .control, at: tick())
        apply(&transcript, [.userTranscript("retry"), .assistantText("For growth."), .responseFinished])
        XCTAssertEqual(transcript.answeredQuestion, "Why are you leaving?")
        // Dropping again on the same question does not loop.
        apply(&transcript, [.userStartedSpeaking, .userTranscript("Why are you leaving?")])
        transcript.connectionInterrupted()
        XCTAssertNil(transcript.takeInterruptedTurn())
    }

    func testNewSpeechCancelsAPendingRetry() {
        var transcript = LiveTranscript()
        apply(&transcript, [.userTranscript("First question?")])
        transcript.connectionInterrupted()
        apply(&transcript, [.userStartedSpeaking])
        XCTAssertNil(transcript.takeInterruptedTurn())
    }

    func testSpeechWithoutTranscriptCanBeCleared() {
        var transcript = LiveTranscript()
        apply(&transcript, [.userStartedSpeaking])
        XCTAssertFalse(transcript.canSendManualInput)
        transcript.speechEnded()
        XCTAssertTrue(transcript.canSendManualInput)
    }
}

extension LiveTranscriptTests {
    func testTimedOutQuestionIsStillRetriedAfterADrop() {
        var transcript = LiveTranscript()
        apply(&transcript, [.userStartedSpeaking, .userTranscript("Why do you want this job?")])
        XCTAssertTrue(transcript.responseTimedOut(), "no text arrived")
        XCTAssertTrue(transcript.canSendManualInput)
        transcript.connectionInterrupted()
        XCTAssertEqual(transcript.takeInterruptedTurn(), .unanswered("Why do you want this job?"))
    }

    func testCutOffAnswerIsRewrittenForTheSameQuestion() {
        var transcript = LiveTranscript()
        questionAndAnswer(&transcript, question: "Walk me through a launch.", parts: ["First we scoped it."], finish: false)
        XCTAssertFalse(transcript.responseTimedOut(), "text had arrived")
        transcript.connectionInterrupted()
        XCTAssertEqual(transcript.takeInterruptedTurn(), .cutOff("Walk me through a launch."))
        _ = transcript.beginManualInput("rewrite", kind: .followUp, at: tick())
        apply(&transcript, [.assistantText("First we scoped it, then we shipped it."), .responseFinished])
        XCTAssertEqual(transcript.answeredQuestion, "Walk me through a launch.")
        XCTAssertEqual(transcript.latestAnswer, "First we scoped it, then we shipped it.")
    }

    func testFinishedAnswerIsNotRetriedAfterADrop() {
        var transcript = LiveTranscript()
        questionAndAnswer(&transcript, question: "Strengths?", parts: ["Clarity."])
        transcript.connectionInterrupted()
        XCTAssertNil(transcript.takeInterruptedTurn())
    }

    func testRejectedHiddenInputIsReportedEvenAfterItsEcho() {
        var transcript = LiveTranscript()
        questionAndAnswer(&transcript, question: "Q?", parts: ["A."])
        _ = transcript.beginManualInput("rewrite it", kind: .followUp, at: tick())
        apply(&transcript, [.userTranscript("rewrite it")]) // the echo clears pending
        XCTAssertEqual(transcript.apply(.inputRejected("busy"), at: tick()).rejectedKind, .followUp)
        _ = transcript.beginManualInput("answer now", kind: .control, at: tick())
        apply(&transcript, [.userTranscript("answer now")])
        XCTAssertEqual(transcript.apply(.assistantText(ListeningMarker.token), at: tick()).rejectedKind, .control)
    }

    func testFillerAfterAPauseKeepsTheQuestionLabel() {
        var transcript = LiveTranscript()
        apply(&transcript, [.userStartedSpeaking, .userTranscript("How do you handle conflict?")])
        clock = clock.addingTimeInterval(3)
        apply(&transcript, [.userStartedSpeaking, .userTranscript("Sure, great question."), .assistantText("I listen first."), .responseFinished])
        XCTAssertEqual(transcript.answeredQuestion, "How do you handle conflict?")
        XCTAssertEqual(transcript.latestHeard, "Sure, great question.")
    }

    func testShortRealQuestionsAreNotFiller() {
        XCTAssertTrue(LiveTranscript.isShortFiller("Sure, great question."))
        XCTAssertTrue(LiveTranscript.isShortFiller("Okay, let me think."))
        XCTAssertFalse(LiveTranscript.isShortFiller("Tell me about yourself."))
        XCTAssertFalse(LiveTranscript.isShortFiller("Why?"))
        XCTAssertFalse(LiveTranscript.isShortFiller("Walk me through your resume please."))
    }
}

extension LiveTranscriptTests {
    func testBargeInMeansTheAnswerIsNotRewrittenAfterADrop() {
        var transcript = LiveTranscript()
        questionAndAnswer(&transcript, question: "Tell me about you.", parts: ["I build apps."], finish: false)
        apply(&transcript, [.userStartedSpeaking]) // the candidate starts reading it aloud
        transcript.connectionInterrupted()
        XCTAssertNil(transcript.takeInterruptedTurn())
    }

    func testCutOffRefinementRepeatsTheSameRequest() {
        var transcript = LiveTranscript()
        questionAndAnswer(&transcript, question: "Q?", parts: ["A long answer."])
        _ = transcript.beginManualInput("rewrite shorter", kind: .followUp, at: tick())
        apply(&transcript, [.userTranscript("rewrite shorter"), .assistantText("A short")])
        transcript.connectionInterrupted()
        XCTAssertEqual(transcript.takeInterruptedTurn(), .cutOff("Q?", hiddenRequest: "rewrite shorter", hiddenKind: .followUp))
    }

    func testStalledRefinementIsNotAnUnansweredQuestion() {
        var transcript = LiveTranscript()
        questionAndAnswer(&transcript, question: "Q?", parts: ["A."])
        _ = transcript.beginManualInput("rewrite", kind: .followUp, at: tick())
        XCTAssertTrue(transcript.isAwaitingFollowUp)
        XCTAssertFalse(transcript.responseTimedOut())
        XCTAssertEqual(transcript.latestAnswer, "A.")
    }

    func testInterruptedPracticeStartIsSentAgainAsIs() {
        var transcript = LiveTranscript()
        let start = "Start the practice interview with one role-specific question."
        _ = transcript.beginManualInput(start, kind: .control, at: tick())
        transcript.connectionInterrupted()
        XCTAssertEqual(transcript.takeInterruptedTurn(), .unanswered("", hiddenRequest: start, hiddenKind: .control))
        XCTAssertNil(transcript.takeInterruptedTurn())
    }
}

final class ConnectionPolicyTests: XCTestCase {
    func testDelaysGrowToACapAndResetAfterHealth() {
        var policy = ReconnectPolicy()
        let delays = (0..<10).map { _ in policy.nextDelay(jitter: 0) }
        XCTAssertEqual(delays.first, .milliseconds(250))
        XCTAssertEqual(delays, delays.sorted())
        XCTAssertEqual(delays.last, ReconnectPolicy.maximumDelay)
        policy.connectionHealthy()
        XCTAssertEqual(policy.nextDelay(jitter: 0), .milliseconds(250))
    }

    func testRateLimitedRetriesWaitAtLeastTheMinimum() {
        var policy = ReconnectPolicy()
        XCTAssertEqual(policy.nextDelay(jitter: 0, minimum: .seconds(5)), .seconds(5))
    }

    func testRenewalHappensOnlyNearTheProviderLimitOrWithVeryLargeContext() {
        var policy = RenewalPolicy()
        for _ in 0..<60 { policy.recordUserTurn(characters: 150); policy.recordAssistantText(characters: 600) }
        XCTAssertFalse(policy.shouldRenew(connectionAge: .seconds(60 * 60)), "a normal hour-long interview does not renew")
        XCTAssertTrue(policy.shouldRenew(connectionAge: RenewalPolicy.maximumConnectionAge))
        policy.reset(seededCharacters: RenewalPolicy.maximumContextCharactersPerConnection)
        XCTAssertTrue(policy.shouldRenew(connectionAge: .seconds(1)))
    }

    func testSentAudioHistoryKeepsTheUnfinishedQuestionWithinBounds() {
        var history = SentAudioHistory()
        history.append(Data(repeating: 1, count: 1_000))
        history.markTurnBoundary()
        XCTAssertTrue(history.sinceTurnBoundary.isEmpty)
        XCTAssertFalse(history.containsSpeech)
        // Speech early in a long quiet stretch is trimmed away: that is a real gap.
        for byte in 0..<50 { history.append(Data(repeating: UInt8(byte), count: 16_000), isSpeech: byte == 3) }
        XCTAssertEqual(history.sinceTurnBoundary.count, SentAudioHistory.maximumBytes)
        XCTAssertEqual(history.sinceTurnBoundary.last, 49, "the newest audio is kept")
        XCTAssertTrue(history.trimmedSpeech)
        XCTAssertFalse(history.containsSpeech, "the only speech was trimmed out")
        XCTAssertEqual(history.tail(bytes: 3).count, 2, "tails stay sample aligned")
        history.markTurnBoundary()
        XCTAssertFalse(history.trimmedSpeech)
        // Trimming silence only is not a gap.
        for byte in 0..<50 { history.append(Data(repeating: UInt8(byte), count: 16_000), isSpeech: byte == 48) }
        XCTAssertFalse(history.trimmedSpeech)
        XCTAssertTrue(history.containsSpeech)
    }
}
