import Foundation
import XCTest
@testable import InterviewPilotCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Scripted stand-in for the WebSocket. It performs the Welcome/Settings
/// handshake automatically unless told not to, records every sent message,
/// and lets a test drop the connection or stall sends.
@MainActor
final class FakeTransport: AgentTransport {
    var httpStatusCode: Int?
    private(set) var sent: [AgentTransportMessage] = []
    private(set) var closed = false
    var autoHandshake = true
    var hangSends = false
    var sendDelay: Duration?
    private var inbox: [Result<AgentTransportMessage, Error>] = []
    private var waiter: CheckedContinuation<AgentTransportMessage, Error>?

    var sentTexts: [String] { sent.compactMap { if case .text(let text) = $0 { return text } else { return nil } } }
    var sentAudio: [Data] { sent.compactMap { if case .data(let data) = $0 { return data } else { return nil } } }
    var sentAudioBytes: Data { sentAudio.reduce(into: Data()) { $0.append($1) } }

    func resume() { if autoHandshake { deliver(#"{"type":"Welcome","request_id":"test"}"#) } }

    func send(_ message: AgentTransportMessage) async throws {
        if closed { throw URLError(.networkConnectionLost) }
        if hangSends { try await Task.sleep(for: .seconds(3_600)) }
        if let sendDelay { try await Task.sleep(for: sendDelay) }
        sent.append(message)
        if autoHandshake, case .text(let text) = message, text.contains(#""type":"Settings""#) {
            deliver(#"{"type":"SettingsApplied"}"#)
        }
    }

    func receive() async throws -> AgentTransportMessage {
        if !inbox.isEmpty { return try inbox.removeFirst().get() }
        if closed { throw URLError(.cancelled) }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func sendPing(_ completion: @escaping @Sendable (Error?) -> Void) { completion(nil) }

    func close() {
        closed = true
        if let waiter {
            self.waiter = nil
            waiter.resume(throwing: URLError(.cancelled))
        }
    }

    func deliver(_ text: String) { push(.success(.text(text))) }
    func drop() { push(.failure(URLError(.networkConnectionLost))) }

    private func push(_ result: Result<AgentTransportMessage, Error>) {
        if let waiter {
            self.waiter = nil
            waiter.resume(with: result)
        } else {
            inbox.append(result)
        }
    }
}

@MainActor
final class FakePathMonitor: NetworkPathMonitoring {
    var isSatisfied = true {
        didSet { if isSatisfied != oldValue { onChange?(isSatisfied) } }
    }
    var onChange: ((Bool) -> Void)?
    var onRouteChange: (() -> Void)?
    func start() {}
    func stop() {}
}

final class DeepgramAgentServiceTests: XCTestCase {
    static let fast = AgentServiceTiming(
        connectTimeout: .milliseconds(300), watchdogInterval: .milliseconds(20),
        audioSendTimeout: .milliseconds(250), pingInterval: .seconds(60), heartbeatTimeout: .seconds(5),
        answerTimeout: .milliseconds(400), keepAliveAfterSilence: .seconds(60), keepAliveInterval: .seconds(60),
        healthyAfter: .milliseconds(200), renewalQuietPeriod: .milliseconds(60), renewalLocalQuietPeriod: .milliseconds(60),
        staleResponseAfter: .milliseconds(300), minimumGapReportInterval: .milliseconds(1),
        maximumOutage: .seconds(60), maximumReplayAge: .seconds(30), offlineProbeInterval: .seconds(30),
        forcedTurnSettle: .milliseconds(100), retryDelayScale: 0.01
    )

    @MainActor
    private final class Harness {
        var transports: [FakeTransport] = []
        var states: [AgentConnectionState] = []
        var events: [AgentEvent] = []
        var gaps = 0
        /// Ordered record of state changes and gap reports.
        var log: [String] = []
        let path = FakePathMonitor()
        var configure: (FakeTransport) -> Void = { _ in }
        let timing: AgentServiceTiming
        init(timing: AgentServiceTiming = DeepgramAgentServiceTests.fast) { self.timing = timing }
        lazy var service: DeepgramAgentService = {
            let service = DeepgramAgentService(timing: timing, pathMonitor: path) { [unowned self] _ in
                let transport = FakeTransport()
                self.configure(transport)
                self.transports.append(transport)
                return transport
            }
            service.onStateChange = { [unowned self] in self.states.append($0); self.log.append("state:\($0)") }
            service.onEvent = { [unowned self] in self.events.append($0) }
            service.onAudioGap = { [unowned self] in self.gaps += 1; self.log.append("gap") }
            return service
        }()
        var latest: FakeTransport { transports[transports.count - 1] }
        var warnings: [String] { events.compactMap { if case .warning(let text) = $0 { return text } else { return nil } } }
        var everFailed: Bool { states.contains { if case .failed = $0 { return true } else { return false } } }

        func connect(history: [AgentHistoryMessage] = []) {
            service.connect(apiKey: "test-key-0123456789", settings: .init(prompt: "Candidate facts", keyterms: ["Acme"]), history: history)
        }

        func completeTurn(_ transport: FakeTransport, question: String = "Question?", answer: String = "Answer.") {
            transport.deliver(#"{"type":"UserStartedSpeaking"}"#)
            transport.deliver(#"{"type":"ConversationText","role":"user","content":"\#(question)"}"#)
            transport.deliver(#"{"type":"ConversationText","role":"assistant","content":"\#(answer)"}"#)
            transport.deliver(#"{"type":"AgentAudioDone"}"#)
        }
    }

    @MainActor
    private func waitUntil(_ seconds: Double = 3, _ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "condition not met in \(seconds)s", file: file, line: line)
    }

    private static func frame(_ byte: UInt8, count: Int = 640) -> Data { Data(repeating: byte, count: count) }
    /// A loud PCM16 frame (alternating +/- 8000).
    private static let loudFrame: Data = {
        var data = Data()
        for index in 0..<320 {
            let sample: Int16 = index.isMultiple(of: 2) ? 8_000 : -8_000
            withUnsafeBytes(of: sample.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }()

    // MARK: Handshake and basics

    @MainActor
    func testHandshakeOrderAndAudioOnlyAfterReady() async {
        let harness = Harness()
        harness.configure = { $0.autoHandshake = false }
        harness.connect()
        harness.service.sendAudio(Self.frame(1)) // before Welcome: discarded
        let transport = harness.latest
        transport.deliver(#"{"type":"Welcome"}"#)
        await waitUntil { transport.sentTexts.count == 1 }
        XCTAssertTrue(transport.sentTexts[0].contains(#""type":"Settings""#))
        XCTAssertTrue(transport.sentTexts[0].contains("Acme"))
        XCTAssertTrue(transport.sentAudio.isEmpty)
        transport.deliver(#"{"type":"SettingsApplied"}"#)
        await waitUntil { harness.service.state == .ready }
        harness.service.sendAudio(Self.frame(2))
        await waitUntil { transport.sentAudio.count == 1 }
        XCTAssertEqual(transport.sentAudio, [Self.frame(2)], "audio from before ready must never be sent")
        harness.service.stop()
    }

    @MainActor
    func testTypedQuestionIsInjectedOnlyWhenReady() async throws {
        let harness = Harness()
        harness.configure = { $0.autoHandshake = false }
        harness.connect()
        do {
            try await harness.service.sendText("Too early?")
            XCTFail("must not send before ready")
        } catch { XCTAssertEqual(error as? AgentClientError, .notReady) }
        harness.latest.deliver(#"{"type":"Welcome"}"#)
        await waitUntil { harness.latest.sentTexts.count == 1 }
        harness.latest.deliver(#"{"type":"SettingsApplied"}"#)
        await waitUntil { harness.service.state == .ready }
        try await harness.service.sendText("What is the team size?")
        XCTAssertTrue(harness.latest.sentTexts.last?.contains("InjectUserMessage") == true)
        harness.service.stop()
    }

    // MARK: Reconnects

    @MainActor
    func testDropReconnectsAndDeliversAudioCapturedDuringTheGap() async {
        let harness = Harness()
        harness.connect()
        await waitUntil { harness.service.state == .ready }
        harness.configure = { $0.autoHandshake = false }
        harness.latest.drop()
        await waitUntil { harness.transports.count == 2 }
        XCTAssertTrue(harness.states.contains(.reconnecting(attempt: 1)))
        let spoken = Self.frame(9)
        harness.service.sendAudio(spoken) // the interviewer keeps talking
        let second = harness.latest
        second.deliver(#"{"type":"Welcome"}"#)
        await waitUntil { second.sentTexts.count == 1 }
        second.deliver(#"{"type":"SettingsApplied"}"#)
        await waitUntil { second.sentAudioBytes.range(of: spoken) != nil }
        XCTAssertEqual(harness.service.state, .ready)
        harness.service.stop()
    }

    @MainActor
    func testUnfinishedQuestionAudioIsReplayedAfterADrop() async {
        let harness = Harness()
        harness.connect()
        await waitUntil { harness.service.state == .ready }
        let first = harness.latest
        first.deliver(#"{"type":"UserStartedSpeaking"}"#)
        let opening = Self.frame(7, count: 2_560)
        harness.service.sendAudio(opening)
        await waitUntil { first.sentAudioBytes.range(of: opening) != nil }
        first.drop() // the dead socket heard the start of the question
        await waitUntil { harness.transports.count == 2 && harness.service.state == .ready }
        await waitUntil { harness.latest.sentAudioBytes.range(of: opening) != nil }
        harness.service.stop()
    }

    @MainActor
    func testManyBlipsAcrossALongInterviewNeverEndTheSession() async {
        let harness = Harness()
        harness.connect()
        for blip in 1...12 {
            await waitUntil { harness.service.state == .ready && harness.transports.count == blip }
            harness.completeTurn(harness.latest)
            await waitUntil { harness.events.filter { $0 == .responseFinished }.count == blip }
            harness.latest.drop()
        }
        await waitUntil { harness.service.state == .ready && harness.transports.count == 13 }
        XCTAssertFalse(harness.everFailed)
        harness.service.stop()
    }

    @MainActor
    func testFlappingConnectionKeepsRetryingWithoutGivingUp() async {
        var timing = Self.fast
        timing.connectTimeout = .milliseconds(40)
        let harness = Harness(timing: timing)
        harness.configure = { $0.autoHandshake = false }
        harness.connect()
        await waitUntil(10) { harness.transports.count >= 15 }
        XCTAssertFalse(harness.everFailed, "retryable failures have no attempt cap")
        harness.configure = { _ in }
        await waitUntil(5) { harness.service.state == .ready }
        harness.service.stop()
    }

    @MainActor
    func testContinuousOutageEventuallyStopsWithAnActionableMessage() async {
        var timing = Self.fast
        timing.maximumOutage = .milliseconds(700)
        let harness = Harness(timing: timing)
        harness.configure = { $0.autoHandshake = false }
        harness.connect()
        await waitUntil(10) { harness.everFailed }
        guard case .failed(let message) = harness.service.state else { return XCTFail() }
        XCTAssertTrue(message.contains("tap Resume"))
    }

    @MainActor
    func testOfflineWaitsForTheNetworkThenReconnectsImmediately() async {
        let harness = Harness()
        harness.connect()
        await waitUntil { harness.service.state == .ready }
        harness.path.isSatisfied = false
        harness.latest.drop()
        await waitUntil { harness.service.state == .waitingForNetwork }
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(harness.transports.count, 1, "no attempts are spent while offline")
        harness.path.isSatisfied = true
        await waitUntil { harness.transports.count == 2 && harness.service.state == .ready }
        XCTAssertFalse(harness.everFailed)
        harness.service.stop()
    }

    @MainActor
    func testRejectedKeyFailsImmediatelyWithoutRetrying() async {
        let harness = Harness()
        harness.configure = { $0.autoHandshake = false; $0.httpStatusCode = 401 }
        harness.connect()
        harness.latest.drop()
        await waitUntil { harness.everFailed }
        XCTAssertEqual(harness.transports.count, 1)
        guard case .failed(let message) = harness.service.state else { return XCTFail() }
        XCTAssertTrue(message.contains("API key"))
    }

    @MainActor
    func testRateLimitIsFatalOnlyBeforeTheFirstConnection() async {
        let fresh = Harness()
        fresh.configure = { $0.autoHandshake = false; $0.httpStatusCode = 429 }
        fresh.connect()
        fresh.latest.drop()
        await waitUntil { fresh.everFailed }

        let running = Harness()
        running.connect()
        await waitUntil { running.service.state == .ready }
        running.configure = { $0.httpStatusCode = 429 }
        running.latest.httpStatusCode = 429
        running.latest.drop()
        await waitUntil { if case .reconnecting = running.service.state { return true } else { return false } }
        XCTAssertFalse(running.everFailed, "our own previous socket may still count against the limit")
        running.service.stop()
    }

    @MainActor
    func testProviderConfigurationErrorIsNotRetried() async {
        let harness = Harness()
        harness.connect()
        await waitUntil { harness.service.state == .ready }
        harness.latest.deliver(#"{"type":"Error","code":"INVALID_SETTINGS","description":"secret detail"}"#)
        await waitUntil { harness.everFailed }
        XCTAssertEqual(harness.transports.count, 1)
    }

    @MainActor
    func testRepeatedAnswerFailuresEscalateButKeepRetrying() async {
        let harness = Harness()
        harness.connect()
        await waitUntil { harness.service.state == .ready }
        harness.latest.deliver(#"{"type":"Error","code":"FAILED_TO_THINK"}"#)
        await waitUntil { harness.transports.count == 2 && harness.service.state == .ready }
        harness.latest.deliver(#"{"type":"Error","code":"FAILED_TO_THINK"}"#)
        await waitUntil { harness.transports.count == 3 }
        XCTAssertTrue(harness.warnings.last?.contains("several times in a row") == true)
        XCTAssertFalse(harness.everFailed)
        harness.service.stop()
    }

    @MainActor
    func testStuckAudioSendReconnects() async {
        let harness = Harness()
        harness.connect()
        await waitUntil { harness.service.state == .ready }
        harness.latest.hangSends = true
        harness.service.sendAudio(Self.frame(1))
        await waitUntil { harness.transports.count == 2 }
        await waitUntil { harness.service.state == .ready }
        harness.service.stop()
    }

    @MainActor
    func testShortStallDropsOldAudioWithoutDisconnecting() async {
        let harness = Harness()
        harness.connect()
        await waitUntil { harness.service.state == .ready }
        let transport = harness.latest
        transport.sendDelay = .milliseconds(50) // slow, but well under the stuck-send limit
        for _ in 0..<250 { harness.service.sendAudio(Self.frame(3)) } // five seconds of audio at once
        await waitUntil { harness.gaps > 0 }
        await waitUntil(6) { transport.sentAudioBytes.count >= AgentAudioQueue.defaultMaximumBytes }
        XCTAssertEqual(harness.service.state, .ready)
        XCTAssertEqual(harness.transports.count, 1)
        XCTAssertFalse(harness.states.contains { if case .reconnecting = $0 { return true } else { return false } })
        harness.service.stop()
    }

    @MainActor
    func testMissingAnswerReconnects() async {
        let harness = Harness()
        harness.connect()
        await waitUntil { harness.service.state == .ready }
        harness.latest.deliver(#"{"type":"ConversationText","role":"user","content":"Hello?"}"#)
        await waitUntil { harness.transports.count == 2 }
        XCTAssertFalse(harness.warnings.isEmpty)
        harness.service.stop()
    }

    @MainActor
    func testStopDuringReconnectNeverReconnects() async {
        var timing = Self.fast
        timing.retryDelayScale = 4 // first retry after at least one second
        let harness = Harness(timing: timing)
        harness.connect()
        await waitUntil { harness.service.state == .ready }
        harness.latest.drop()
        await waitUntil { if case .reconnecting = harness.service.state { return true } else { return false } }
        XCTAssertEqual(harness.transports.count, 1)
        harness.service.stop()
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(harness.transports.count, 1)
        XCTAssertEqual(harness.service.state, .idle)
    }

    // MARK: Renewal

    @MainActor
    func testRenewalAtTheProviderLimitIsSeamlessAndKeepsHistory() async {
        let harness = Harness()
        harness.connect()
        await waitUntil { harness.service.state == .ready }
        let first = harness.latest
        harness.completeTurn(first, question: "Q1", answer: "A1")
        harness.service.updateHistory([.init(role: .user, content: "Q1"), .init(role: .assistant, content: "A1")])
        first.deliver(#"{"type":"Warning","code":"MAXIMUM_SESSION_LENGTH_APPROACHING"}"#)
        await waitUntil { harness.transports.count == 2 }
        XCTAssertTrue(harness.states.contains(.renewing))
        XCTAssertFalse(harness.states.contains { if case .reconnecting = $0 { return true } else { return false } })
        XCTAssertTrue(harness.warnings.isEmpty, "renewal is silent")
        harness.service.sendAudio(Self.frame(4))
        await waitUntil { harness.service.state == .ready && harness.latest.sentAudioBytes.range(of: Self.frame(4)) != nil }
        XCTAssertTrue(harness.latest.sentTexts[0].contains("A1"))
        harness.service.stop()
    }

    @MainActor
    func testRenewalNeverInterruptsAQuestionInProgress() async {
        let harness = Harness()
        harness.connect()
        await waitUntil { harness.service.state == .ready }
        let first = harness.latest
        first.deliver(#"{"type":"UserStartedSpeaking"}"#)
        first.deliver(#"{"type":"Warning","code":"MAXIMUM_SESSION_LENGTH_APPROACHING"}"#)
        try? await Task.sleep(for: .milliseconds(500)) // far beyond every quiet period
        XCTAssertEqual(harness.transports.count, 1, "speech without a confirmed turn end blocks renewal")
        harness.completeTurn(first)
        await waitUntil { harness.transports.count == 2 }
        harness.service.stop()
    }

    @MainActor
    func testRenewalWaitsForTheMicrophoneToGoQuiet() async {
        // The local quiet window is generous here so CI timer slop between
        // frames cannot look like silence.
        var timing = Self.fast
        timing.renewalLocalQuietPeriod = .milliseconds(500)
        let harness = Harness(timing: timing)
        harness.connect()
        await waitUntil { harness.service.state == .ready }
        let first = harness.latest
        harness.service.sendAudio(Self.loudFrame)
        await waitUntil { first.sentAudioBytes.range(of: Self.loudFrame) != nil }
        first.deliver(#"{"type":"Warning","code":"MAXIMUM_SESSION_LENGTH_APPROACHING"}"#)
        // Speech the provider has not reported yet keeps the connection.
        for _ in 0..<15 {
            harness.service.sendAudio(Self.loudFrame)
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(harness.transports.count, 1)
        await waitUntil { harness.transports.count == 2 }
        harness.service.stop()
    }

    // MARK: Settings and turn control

    @MainActor
    func testRejectedStandardSettingsFallBackToCompatibilityOnce() async {
        let harness = Harness()
        harness.configure = { $0.autoHandshake = false }
        harness.connect()
        let first = harness.latest
        first.deliver(#"{"type":"Welcome"}"#)
        await waitUntil { first.sentTexts.count == 1 }
        XCTAssertTrue(first.sentTexts[0].contains("gpt-4.1-nano"))
        first.deliver(#"{"type":"Error","code":"INVALID_SETTINGS","description":"unknown field"}"#)
        await waitUntil { harness.transports.count == 2 }
        let second = harness.latest
        second.deliver(#"{"type":"Welcome"}"#)
        await waitUntil { second.sentTexts.count == 1 }
        XCTAssertFalse(second.sentTexts[0].contains("gpt-4.1-nano"))
        XCTAssertFalse(second.sentTexts[0].contains("keyterms"))
        second.deliver(#"{"type":"SettingsApplied"}"#)
        await waitUntil { harness.service.state == .ready }
        harness.service.stop()
        harness.connect()
        let third = harness.latest
        third.deliver(#"{"type":"Welcome"}"#)
        await waitUntil { third.sentTexts.count == 1 }
        XCTAssertTrue(third.sentTexts[0].contains("gpt-4.1-nano"), "a new session starts from the standard profile")
        harness.service.stop()
    }

    @MainActor
    func testForceEndTurnFollowsQueuedAudio() async throws {
        let harness = Harness()
        harness.connect()
        await waitUntil { harness.service.state == .ready }
        let transport = harness.latest
        transport.sendDelay = .milliseconds(10)
        let last = Self.frame(5)
        harness.service.sendAudio(Self.frame(6))
        harness.service.sendAudio(last)
        try await harness.service.forceEndTurn()
        let lastAudioIndex = try XCTUnwrap(transport.sent.lastIndex { if case .data(let d) = $0 { return d.suffix(640) == last } else { return false } })
        let endIndex = try XCTUnwrap(transport.sent.lastIndex(of: .text(DeepgramProtocol.forceEndTurn)))
        XCTAssertLessThan(lastAudioIndex, endIndex, "the question's last words must precede ForceEndTurn")
        harness.service.stop()
    }

    @MainActor
    func testSilentlyDeadSocketStillReplaysLoudAudio() async {
        let harness = Harness()
        harness.connect()
        await waitUntil { harness.service.state == .ready }
        let first = harness.latest
        // Speech the dead socket never reported: no UserStartedSpeaking.
        for _ in 0..<5 { harness.service.sendAudio(Self.loudFrame) }
        await waitUntil { first.sentAudioBytes.count >= 5 * Self.loudFrame.count }
        first.drop()
        await waitUntil { harness.transports.count == 2 && harness.service.state == .ready }
        await waitUntil { harness.latest.sentAudioBytes.range(of: Self.loudFrame) != nil }
        harness.service.stop()
    }

    @MainActor
    func testStaleReplayGapIsReportedAfterReconnecting() async {
        var timing = Self.fast
        timing.maximumReplayAge = .milliseconds(1)
        timing.retryDelayScale = 0.2 // first retry after about 50 ms, longer than the replay age
        let harness = Harness(timing: timing)
        harness.connect()
        await waitUntil { harness.service.state == .ready }
        harness.latest.deliver(#"{"type":"UserStartedSpeaking"}"#)
        harness.service.sendAudio(Self.loudFrame)
        await waitUntil { !harness.latest.sentAudio.isEmpty }
        harness.latest.drop()
        await waitUntil { harness.transports.count == 2 && harness.service.state == .ready }
        await waitUntil { harness.log.last == "gap" }
        let lastReady = harness.log.lastIndex(of: "state:ready") ?? -1
        let lastGap = harness.log.lastIndex(of: "gap") ?? -1
        XCTAssertGreaterThan(lastGap, lastReady, "the gap notice must come after the reconnected state")
        harness.service.stop()
    }

    @MainActor
    func testForcedEndOfAWordlessTurnClearsTheSpeakingState() async throws {
        let harness = Harness()
        harness.connect()
        await waitUntil { harness.service.state == .ready }
        harness.latest.deliver(#"{"type":"UserStartedSpeaking"}"#) // a cough, no words
        await waitUntil { harness.service.isUserSpeaking }
        try await harness.service.forceEndTurn()
        await waitUntil { !harness.service.isUserSpeaking }
        harness.service.stop()
    }

    @MainActor
    func testForcedEndWithATranscriptKeepsNormalFlow() async throws {
        let harness = Harness()
        harness.connect()
        await waitUntil { harness.service.state == .ready }
        let transport = harness.latest
        transport.deliver(#"{"type":"UserStartedSpeaking"}"#)
        await waitUntil { harness.service.isUserSpeaking }
        try await harness.service.forceEndTurn()
        transport.deliver(#"{"type":"ConversationText","role":"user","content":"Why this role?"}"#)
        await waitUntil { !harness.service.isUserSpeaking }
        XCTAssertTrue(harness.events.contains(.userTranscript("Why this role?")))
        harness.service.stop()
    }
}
