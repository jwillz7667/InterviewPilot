import Foundation
import XCTest
@testable import InterviewPilotCore

final class DeepgramProtocolTests: XCTestCase, @unchecked Sendable {
    func testSettingsUseOnlyDeepgramManagedModelsAndPCM() throws {
        let text = try DeepgramProtocol.settings(.init(prompt: "Candidate facts"), history: [
            .init(role: .user, content: "Tell me about a project."),
            .init(role: .assistant, content: "I built a delivery application.")
        ])
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let audio = try XCTUnwrap(root["audio"] as? [String: Any])
        let input = try XCTUnwrap(audio["input"] as? [String: Any])
        XCTAssertEqual(input["encoding"] as? String, "linear16")
        XCTAssertEqual(input["sample_rate"] as? Int, 16_000)
        XCTAssertEqual(root["mip_opt_out"] as? Bool, true)
        let agent = try XCTUnwrap(root["agent"] as? [String: Any])
        XCTAssertNil(agent["greeting"], "Do not speak an unsolicited greeting at interview start")
        let think = try XCTUnwrap(agent["think"] as? [[String: Any]])
        XCTAssertEqual(think.count, 2)
        for provider in think {
            XCTAssertNil(provider["endpoint"], "Custom endpoints would require another provider key")
            XCTAssertEqual(provider["prompt"] as? String, "Candidate facts")
        }
        let context = try XCTUnwrap(agent["context"] as? [String: Any])
        let messages = try XCTUnwrap(context["messages"] as? [[String: String]])
        XCTAssertEqual(messages.map { $0["type"] }, ["History", "History"])
        XCTAssertEqual(messages.map { $0["role"] }, ["user", "assistant"])
        XCTAssertFalse(text.contains("Authorization"))
        XCTAssertFalse(text.contains("api_key"))
    }

    func testPromptLimitRejectsRatherThanSilentlyRemovingCandidateFacts() {
        XCTAssertThrowsError(try DeepgramProtocol.settings(.init(prompt: String(repeating: "a", count: 25_001)), history: [])) {
            XCTAssertEqual($0 as? AgentClientError, .promptTooLong)
        }
        XCTAssertThrowsError(try DeepgramProtocol.settings(.init(prompt: " \n "), history: [])) {
            XCTAssertEqual($0 as? AgentClientError, .emptyPrompt)
        }
    }

    func testHistoryKeepsRecentMessagesInOrderWithinMemoryBudget() {
        let original = (0..<80).map { index in
            AgentHistoryMessage(role: index.isMultiple(of: 2) ? .user : .assistant,
                                content: "Turn \(index) " + String(repeating: "x", count: 2_000))
        }
        let bounded = DeepgramProtocol.boundedHistory(original)
        XCTAssertLessThanOrEqual(bounded.count, DeepgramProtocol.maximumHistoryMessages)
        XCTAssertLessThanOrEqual(bounded.reduce(0) { $0 + $1.content.count }, DeepgramProtocol.maximumHistoryCharacters)
        XCTAssertTrue(bounded.last?.content.hasPrefix("Turn 79 ") == true)
        XCTAssertFalse(bounded.contains { $0.content.hasPrefix("Turn 0 ") })
        XCTAssertEqual(bounded.map(\.role).last, .assistant)
    }

    func testInjectionEscapesTextAndRejectsEmptyOrOversizedQuestion() throws {
        let input = "Explain \"quoted\" input\nwith a newline."
        let payload = try DeepgramProtocol.injectUser(input)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: String])
        XCTAssertEqual(object["type"], "InjectUserMessage")
        XCTAssertEqual(object["content"], input)
        XCTAssertThrowsError(try DeepgramProtocol.injectUser(" \n"))
        XCTAssertThrowsError(try DeepgramProtocol.injectUser(String(repeating: "x", count: 8_001)))
    }

    func testServerConversationAndHandshakeEvents() throws {
        XCTAssertEqual(try DeepgramProtocol.decode(#"{"type":"Welcome","request_id":"example"}"#), .welcome)
        XCTAssertEqual(try DeepgramProtocol.decode(#"{"type":"SettingsApplied"}"#), .settingsApplied)
        XCTAssertEqual(try DeepgramProtocol.decode(#"{"type":"ConversationText","role":"user","content":"Why this role?"}"#), .event(.userTranscript("Why this role?")))
        XCTAssertEqual(try DeepgramProtocol.decode(#"{"type":"ConversationText","role":"assistant","content":"It matches my experience."}"#), .event(.assistantText("It matches my experience.")))
        XCTAssertEqual(try DeepgramProtocol.decode(#"{"type":"UserStartedSpeaking"}"#), .event(.userStartedSpeaking))
        XCTAssertEqual(try DeepgramProtocol.decode(#"{"type":"AgentAudioDone"}"#), .event(.responseFinished))
        XCTAssertEqual(try DeepgramProtocol.decode(#"{"type":"FutureEvent","new_field":true}"#), .unknown)
        XCTAssertThrowsError(try DeepgramProtocol.decode("not json"))
    }

    func testLatencyHandlesMissingAndInvalidFields() throws {
        XCTAssertEqual(try DeepgramProtocol.decode(#"{"type":"LatencyReport","ttt_text_latency":0.25,"stt_latency":-1}"#),
                       .event(.latency(.init(transcription: nil, firstText: 0.25, total: nil))))
    }

    func testRefusedInjectionIsActionableAndDoesNotExposeProviderDetails() throws {
        let decoded = try DeepgramProtocol.decode(#"{"type":"InjectionRefused","message":"private request body"}"#)
        guard case .event(.inputRejected(let message)) = decoded else {
            return XCTFail("A refused input must not be silently discarded")
        }
        XCTAssertTrue(message.contains("submit it again"))
        XCTAssertFalse(message.contains("private request body"))
    }

    func testSpeechRaceWarningRejectsManualInputWithoutFailingConnection() throws {
        let decoded = try DeepgramProtocol.decode(#"{"type":"Warning","code":"INJECT_USER_MESSAGE_DURING_USER_SPEECH","description":"private request body"}"#)
        guard case .event(.inputRejected(let message)) = decoded else {
            return XCTFail("Speech races must return rejected manual input to the UI")
        }
        XCTAssertTrue(message.contains("speaker to finish"))
        XCTAssertFalse(message.contains("private request body"))
        XCTAssertEqual(try DeepgramProtocol.decode(#"{"type":"Warning","code":"THINK_REQUEST_FAILED"}"#),
                       .warning(code: "THINK_REQUEST_FAILED"))
    }

    func testDocumentedSessionLimitWarningSchedulesRenewal() throws {
        let decoded = try DeepgramProtocol.decode(#"{"type":"Warning","code":"MAXIMUM_SESSION_LENGTH_APPROACHING"}"#)
        XCTAssertEqual(decoded, .warning(code: "MAXIMUM_SESSION_LENGTH_APPROACHING"))
        XCTAssertTrue(DeepgramProtocol.warning(code: "MAXIMUM_SESSION_LENGTH_APPROACHING")?.contains("reconnect between turns") == true)
        XCTAssertNil(DeepgramProtocol.warning(code: "SPEAK_REQUEST_FAILED"), "voice details are irrelevant to a text-only app")
        XCTAssertNil(DeepgramProtocol.warning(code: "SOME_FUTURE_WARNING"))
    }

    func testProviderSecretsAreNeverCopiedIntoUserFacingFailures() throws {
        let error = try DeepgramProtocol.decode(#"{"type":"Error","code":"INVALID_SETTINGS","description":"sensitive upstream credential and payload"}"#)
        guard case .error(let code) = error else { return XCTFail("Expected error") }
        let failure = DeepgramProtocol.failure(code: code)
        XCTAssertFalse(failure.canRetry)
        XCTAssertFalse(failure.message.contains("sensitive"))
        XCTAssertFalse(DeepgramProtocol.failure(code: "UNKNOWN", httpStatus: 401).canRetry)
        XCTAssertFalse(DeepgramProtocol.failure(code: "UNKNOWN", httpStatus: 402).canRetry)
        XCTAssertFalse(DeepgramProtocol.failure(code: "UNKNOWN", httpStatus: 429).canRetry)
        XCTAssertTrue(DeepgramProtocol.failure(code: "SERVER_GOING_AWAY").canRetry)
    }

    func testAudioIsDiscardedBeforeReadyAndAfterStop() {
        let queue = AgentAudioQueue(maximumBytes: 8)
        queue.push(Data([1, 1]))
        XCTAssertNil(queue.pop())
        _ = queue.start()
        queue.push(Data([2, 2]))
        XCTAssertEqual(queue.pop(), Data([2, 2]))
        queue.push(Data([3, 3]))
        queue.stop()
        XCTAssertEqual(queue.bufferedBytes, 0)
        queue.push(Data([4, 4]))
        XCTAssertNil(queue.pop())
    }

    func testSlowSocketCannotBuildUnboundedAudioDelay() {
        let queue = AgentAudioQueue(maximumBytes: 8)
        _ = queue.start()
        for byte in UInt8(0)..<UInt8(20) { queue.push(Data(repeating: byte, count: 4)) }
        XCTAssertLessThanOrEqual(queue.bufferedBytes, 8)
        XCTAssertTrue(queue.takeDroppedFlag())
        XCTAssertFalse(queue.takeDroppedFlag())
        XCTAssertEqual(queue.pop(), Data(repeating: 18, count: 4))
        XCTAssertEqual(queue.pop(), Data(repeating: 19, count: 4))
        XCTAssertNil(queue.pop())
    }

    func testMalformedAndOversizedPCMTriggersGap() {
        let queue = AgentAudioQueue(maximumBytes: 8)
        _ = queue.start()
        queue.push(Data([1]))
        XCTAssertTrue(queue.takeDroppedFlag())
        queue.push(Data(repeating: 1, count: 10))
        XCTAssertTrue(queue.takeDroppedFlag())
        XCTAssertEqual(queue.bufferedBytes, 0)
    }

    func testReconnectCreatesNewAudioStreamAndNeverReplaysOldAudio() async {
        let queue = AgentAudioQueue(maximumBytes: 8)
        let first = queue.start()
        queue.push(Data([1, 1]))
        queue.stop()
        let second = queue.start()
        queue.push(Data([2, 2]))
        var iterator = second.makeAsyncIterator()
        _ = await iterator.next()
        XCTAssertEqual(queue.pop(), Data([2, 2]))
        XCTAssertNil(queue.pop())
        queue.stop()
        // Keep the original stream alive through reconnect, as a retiring
        // sender task can be. It must not consume the new connection's signal.
        _ = first
    }

    func testKeytermsAreSentOnlyWhenPresentAndAreBounded() throws {
        let without = try DeepgramProtocol.settings(.init(prompt: "Facts"), history: [])
        XCTAssertFalse(without.contains("keyterms"))
        let terms = ["Acme", "acme", " SwiftUI ", ""] + (0..<100).map { "Term\($0)" } + [String(repeating: "x", count: 80)]
        let bounded = DeepgramProtocol.boundedKeyterms(terms)
        XCTAssertEqual(bounded.first, "Acme")
        XCTAssertEqual(bounded[1], "SwiftUI")
        XCTAssertEqual(bounded.count, DeepgramProtocol.maximumKeyterms)
        XCTAssertFalse(bounded.contains { $0.count > DeepgramProtocol.maximumKeytermCharacters })
        let with = try DeepgramProtocol.settings(.init(prompt: "Facts", keyterms: ["Acme"]), history: [])
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(with.utf8)) as? [String: Any])
        let agent = try XCTUnwrap(root["agent"] as? [String: Any])
        let listen = try XCTUnwrap((agent["listen"] as? [String: Any])?["provider"] as? [String: Any])
        XCTAssertEqual(listen["keyterms"] as? [String], ["Acme"])
    }

    func testTransientModelAndAnswerFailuresReconnectInsteadOfEndingTheInterview() {
        XCTAssertTrue(DeepgramProtocol.failure(code: "FAILED_TO_THINK").canRetry)
        XCTAssertTrue(DeepgramProtocol.failure(code: "NO_ANSWER").canRetry)
        XCTAssertTrue(DeepgramProtocol.failure(code: "AUDIO_SEND_TIMEOUT").canRetry)
        XCTAssertFalse(DeepgramProtocol.failure(code: "INVALID_SETTINGS").canRetry)
    }

    func testDefaultQueueHoldsThreeSecondsAndOverflowIsNotFatal() {
        let queue = AgentAudioQueue()
        XCTAssertEqual(queue.maximumBytes, 96_000)
        _ = queue.start()
        let frame = Data(count: 640)
        for _ in 0..<200 { queue.push(frame) } // four seconds without a consumer
        XCTAssertEqual(queue.bufferedBytes, 96_000)
        XCTAssertTrue(queue.takeDroppedFlag())
        // Newest audio is kept, and the queue keeps working.
        queue.push(Data(repeating: 7, count: 640))
        var last: Data?
        while let next = queue.pop() { last = next }
        XCTAssertEqual(last, Data(repeating: 7, count: 640))
    }

    func testBatchPopJoinsBacklogWithinLimit() {
        let queue = AgentAudioQueue(maximumBytes: 10_000)
        _ = queue.start()
        for index in 0..<10 { queue.push(Data(repeating: UInt8(index), count: 640)) }
        let first = queue.popBatch(maximumBytes: 2_000)
        XCTAssertEqual(first?.count, 1_920)
        XCTAssertEqual(first?.first, 0)
        XCTAssertEqual(first?.last, 2)
        XCTAssertEqual(queue.bufferedBytes, 7 * 640)
        var total = 0
        while let batch = queue.popBatch(maximumBytes: 2_000) { total += batch.count }
        XCTAssertEqual(total, 7 * 640)
        XCTAssertNil(queue.popBatch(maximumBytes: 2_000))
    }

    func testPlannedRenewalKeepsAudioCapturedBetweenConnections() async {
        let queue = AgentAudioQueue(maximumBytes: 8)
        _ = queue.start()
        queue.push(Data([1, 1]))
        queue.detachConsumer()
        queue.push(Data([2, 2])) // spoken while the next connection opens
        let next = queue.start(retainingBufferedAudio: true)
        var iterator = next.makeAsyncIterator()
        _ = await iterator.next()
        XCTAssertEqual(queue.pop(), Data([1, 1]))
        XCTAssertEqual(queue.pop(), Data([2, 2]))
        // A normal start never replays earlier audio.
        queue.push(Data([3, 3]))
        _ = queue.start()
        XCTAssertNil(queue.pop())
    }

    private func settingsObject(_ profile: AgentSettingsProfile) throws -> [String: Any] {
        let text = try DeepgramProtocol.settings(.init(prompt: "Facts", keyterms: ["Acme"], profile: profile), history: [])
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    func testStandardSettingsUseVerifiedLowLatencyOptions() throws {
        let root = try settingsObject(.standard)
        let output = try XCTUnwrap((root["audio"] as? [String: Any])?["output"] as? [String: Any])
        XCTAssertEqual(output["encoding"] as? String, "mulaw")
        XCTAssertEqual(output["sample_rate"] as? Int, 8_000)
        let agent = try XCTUnwrap(root["agent"] as? [String: Any])
        let listen = try XCTUnwrap((agent["listen"] as? [String: Any])?["provider"] as? [String: Any])
        XCTAssertEqual(listen["model"] as? String, "flux-general-en")
        XCTAssertEqual(listen["version"] as? String, "v2")
        let eager = try XCTUnwrap(listen["eager_eot_threshold"] as? Double)
        let confirm = try XCTUnwrap(listen["eot_threshold"] as? Double)
        XCTAssertTrue((0.3...0.9).contains(eager) && eager <= confirm, "Flux requires 0.3-0.9 and eager <= eot")
        XCTAssertTrue((0.5...1.0).contains(confirm))
        let think = try XCTUnwrap(agent["think"] as? [[String: Any]])
        let models = think.compactMap { ($0["provider"] as? [String: Any])?["model"] as? String }
        XCTAssertEqual(models, ["gpt-4.1-mini", "gpt-4.1-nano"])
        let speak = try XCTUnwrap(agent["speak"] as? [[String: Any]])
        XCTAssertEqual(speak.count, 2)
        XCTAssertEqual((speak[0]["provider"] as? [String: Any])?["model"] as? String, "flux-kit-en")
    }

    func testCompatibilitySettingsAreMinimal() throws {
        let root = try settingsObject(.compatibility)
        let agent = try XCTUnwrap(root["agent"] as? [String: Any])
        XCTAssertNotNil(agent["think"] as? [String: Any], "single think object")
        XCTAssertNotNil(agent["speak"] as? [String: Any], "single speak object")
        let listen = try XCTUnwrap((agent["listen"] as? [String: Any])?["provider"] as? [String: Any])
        XCTAssertNil(listen["keyterms"])
        XCTAssertNil(listen["eager_eot_threshold"])
    }

    func testHistoryMergesSameRoleAndSummarizesOlderTurns() {
        var history: [AgentHistoryMessage] = []
        for turn in 0..<60 {
            history.append(.init(role: .user, content: "Question \(turn) part one"))
            history.append(.init(role: .user, content: "and part two?"))
            history.append(.init(role: .assistant, content: "Answer \(turn). " + String(repeating: "Detail. ", count: 60)))
        }
        let plan = DeepgramProtocol.contextPlan(history)
        XCTAssertFalse(zip(plan.messages, plan.messages.dropFirst()).contains { $0.role == $1.role }, "same-role runs are merged")
        XCTAssertLessThanOrEqual(plan.messages.reduce(0) { $0 + $1.content.count }, DeepgramProtocol.maximumHistoryCharacters)
        XCTAssertTrue(plan.messages.last?.content.hasPrefix("Answer 59.") == true)
        let digest = try? XCTUnwrap(plan.digest)
        XCTAssertTrue(digest?.contains("Question 0 part one") == true || digest?.contains("Answer 0.") == true || (digest?.count ?? 0) > 0)
        XCTAssertLessThanOrEqual(digest?.count ?? 0, DeepgramProtocol.maximumDigestCharacters)
        let settings = (try? DeepgramProtocol.settings(.init(prompt: "Facts"), history: history)) ?? ""
        XCTAssertTrue(settings.contains("earlier_interview_summary"))
    }

    func testDigestNeverPushesThePromptOverTheLimit() {
        let prompt = String(repeating: "p", count: DeepgramProtocol.maximumPromptCharacters - 100)
        XCTAssertEqual(DeepgramProtocol.promptWithDigest(prompt, digest: String(repeating: "d", count: 5_000)), prompt)
        let roomy = DeepgramProtocol.promptWithDigest("Facts", digest: "Heard: Q")
        XCTAssertTrue(roomy.contains("Heard: Q"))
    }

    func testRMSDetectsSpeechLevel() {
        XCTAssertEqual(DeepgramProtocol.rms(ofPCM16: Data(count: 640)), 0)
        var loud = Data()
        for _ in 0..<320 { withUnsafeBytes(of: Int16(16_384).littleEndian) { loud.append(contentsOf: $0) } }
        XCTAssertEqual(DeepgramProtocol.rms(ofPCM16: loud), 0.5, accuracy: 0.001)
    }
}
