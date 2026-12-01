import AVFoundation
import Dispatch
import Foundation
import Observation
import Synchronization
import UIKit

nonisolated enum AudioCaptureError: LocalizedError {
    case microphonePermissionDenied
    case engineSetupFailed(String)

    var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            return "Microphone access is turned off."
        case .engineSetupFailed(let detail):
            return "Audio capture could not start because \(detail)."
        }
    }
}

/// Owns the microphone for a live interview and keeps it running.
///
/// The owner's intent (`wantsListening`) is separate from engine health.
/// Recoverable events (route changes, engine reconfiguration, media-services
/// resets, stalls, interruptions) restart capture automatically and report what
/// happened. When a restart fails or capture keeps stopping, the engine is
/// released, the audio session stays active, and capture retries with backoff,
/// on route changes and on every `resumeIfNeeded()`. Only revoked microphone
/// permission stops capture for good, so a long interview does not depend on
/// someone watching the screen.
@MainActor @Observable
final class AudioCaptureService {
    private(set) var isCapturing = false
    private(set) var isInterrupted = false
    /// The engine is down and capture retries automatically. The intent to
    /// capture is unchanged.
    private(set) var isRecovering = false
    private(set) var audioLevel: Float = 0
    /// The input in use, for example "iPhone Microphone".
    private(set) var inputName = ""

    /// The owner's intent to capture: true from `startCapture()` until
    /// `stopCapture()`, including while interrupted or recovering.
    var wantsListening: Bool { wantsCapture }

    /// Called on the audio processing queue, off the main actor, with 80 ms
    /// chunks of PCM16 mono audio at the target rate (16 kHz by default).
    /// The consumer must enqueue without blocking.
    @ObservationIgnored var onAudioBuffer: (@Sendable (Data) -> Void)?
    /// `true` when an interruption (call, Siri, alarm) stops capture, `false`
    /// when capture resumed afterwards.
    @ObservationIgnored var onInterruption: ((Bool) -> Void)?
    /// Capture restarted itself. The message is a complete sentence with no
    /// action instructions.
    @ObservationIgnored var onRecovered: ((String) -> Void)?
    /// Capture is down and retrying automatically. The message is a complete
    /// sentence with no action instructions.
    @ObservationIgnored var onRecovering: ((String) -> Void)?
    /// Local audio was dropped (late, oversized or malformed buffers, or a full
    /// ring). Called at most once per `dropReportInterval`.
    @ObservationIgnored var onAudioDropped: (() -> Void)?
    /// Terminal only: microphone permission was revoked. Capture has stopped.
    @ObservationIgnored var onError: ((Error) -> Void)?

    /// UserDefaults bool. When false (the default) the built-in microphone, which
    /// hears the interviewer's speaker, is kept even when a wired or USB
    /// microphone is connected. When true, iOS may route to those inputs.
    nonisolated static let useExternalMicrophoneKey = "useExternalMicrophone"

    static let maximumRestartsPerMinute = 5
    /// Longer than the largest input tap block (400 ms).
    static let stallTimeout: Duration = .seconds(2)
    /// Delays between automatic recovery attempts; the last one repeats.
    static let retryDelays: [Duration] = [.seconds(1), .seconds(5), .seconds(15), .seconds(30), .seconds(60)]
    /// Continuous capture for this long restores the restart budget and short retry delays.
    static let healthyPeriod: Duration = .seconds(120)
    static let dropReportInterval: Duration = .seconds(20)
    /// AVAudioSession.InterruptionReason.appWasSuspended, deprecated since iOS 16.
    private static let appWasSuspendedReason: UInt = 1

    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var sinkNode: AVAudioSinkNode?
    @ObservationIgnored private var processor: AudioBufferProcessor?
    @ObservationIgnored private var levelTask: Task<Void, Never>?
    @ObservationIgnored private var restartTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var notificationTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var engineToken: NSObjectProtocol?
    @ObservationIgnored private var restartTimes: [ContinuousClock.Instant] = []
    @ObservationIgnored private var retryAttempt = 0
    @ObservationIgnored private var healthySince: ContinuousClock.Instant?
    @ObservationIgnored private var lastDropReport: ContinuousClock.Instant?
    @ObservationIgnored private var tapInstalled = false
    /// Sink-node failures on the current input. A start that throws can be a
    /// transient route change, so it takes two; a sink that starts but never
    /// delivers audio is decisive. The count is kept per input (not reset on
    /// every unmute), so a sink proven silent is not retried with a stall
    /// each time capture starts.
    @ObservationIgnored private var sinkNodeFailures = 0
    @ObservationIgnored private var sinkNodeFailureInput = ""
    private static let maximumSinkNodeFailures = 2
    private var sinkNodeUnusable: Bool {
        sinkNodeFailureInput == inputUID && sinkNodeFailures >= Self.maximumSinkNodeFailures
    }

    private func recordSinkNodeFailure(decisive: Bool) {
        if sinkNodeFailureInput != inputUID {
            sinkNodeFailureInput = inputUID
            sinkNodeFailures = 0
        }
        sinkNodeFailures = decisive ? Self.maximumSinkNodeFailures : sinkNodeFailures + 1
    }
    @ObservationIgnored private var inputUID = ""
    @ObservationIgnored private var captureGeneration = UUID()
    private var wantsCapture = false
    private let targetSampleRate: Double
    private let sessionMode: AVAudioSession.Mode
    private let categoryOptions: AVAudioSession.CategoryOptions
    private let bufferDurationSeconds: Double

    private enum RestartCause {
        case routeChanged, engineReconfigured, mediaServicesReset, stalled, conversionFailed
    }

    init(
        targetSampleRate: Double = 16_000,
        sessionMode: AVAudioSession.Mode = .measurement,
        // No Bluetooth HFP: a headset connected to the phone would hear the
        // candidate instead of the interviewer and degrade audio to 8-16 kHz.
        categoryOptions: AVAudioSession.CategoryOptions = [.defaultToSpeaker],
        bufferDurationSeconds: Double = 0.02
    ) {
        self.targetSampleRate = targetSampleRate
        self.sessionMode = sessionMode
        self.categoryOptions = categoryOptions
        self.bufferDurationSeconds = min(max(bufferDurationSeconds, 0.01), 0.05)
        registerNotifications()
    }

    isolated deinit {
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
        if let engineToken { NotificationCenter.default.removeObserver(engineToken) }
        levelTask?.cancel()
        restartTask?.cancel()
        retryTask?.cancel()
        audioEngine?.stop()
        processor?.stop()
    }

    func ensureMicrophonePermission() async throws {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return
        case .undetermined:
            guard await AVAudioApplication.requestRecordPermission() else {
                throw AudioCaptureError.microphonePermissionDenied
            }
        case .denied:
            throw AudioCaptureError.microphonePermissionDenied
        @unknown default:
            throw AudioCaptureError.microphonePermissionDenied
        }
    }

    /// Starts capture, or does nothing when already capturing. When it throws,
    /// the intent to capture is cleared.
    func startCapture() throws {
        guard AVAudioApplication.shared.recordPermission == .granted else {
            throw AudioCaptureError.microphonePermissionDenied
        }
        wantsCapture = true
        guard !isCapturing else { return }
        cancelPendingAttempts()
        restartTimes.removeAll()
        retryAttempt = 0
        do {
            try startEngine()
        } catch {
            stopCapture()
            throw error
        }
        isInterrupted = false
        isRecovering = false
    }

    /// Stops capture and releases the microphone for other apps.
    func stopCapture() {
        wantsCapture = false
        isInterrupted = false
        isRecovering = false
        cancelPendingAttempts()
        retryAttempt = 0
        teardownEngine()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Brings capture back when the owner still wants to listen but the engine
    /// is down (interrupted, recovering or between restarts). Call it when the
    /// app returns to the foreground and when the connection becomes ready.
    /// Failure is never reported through `onError`: the state stays interrupted
    /// or recovering and another attempt follows later.
    func resumeIfNeeded() {
        guard wantsCapture, !isCapturing else { return }
        attemptRecovery()
    }

    // MARK: Engine

    private func configureSession() throws {
        guard targetSampleRate.isFinite, targetSampleRate > 0 else {
            throw AudioCaptureError.engineSetupFailed("the capture sample rate is invalid")
        }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: sessionMode, options: categoryOptions)
        // Answer haptics must still fire while the microphone records.
        try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        // An incoming call alert must not stop capture; answering the call still does.
        try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
        // Preferences only: the hardware may keep its own rate and buffer size.
        try? session.setPreferredSampleRate(targetSampleRate)
        try? session.setPreferredIOBufferDuration(bufferDurationSeconds)
        try session.setActive(true)
        applyPreferredInput(session)
        let input = session.currentRoute.inputs.first
        inputName = input?.portName ?? ""
        inputUID = input?.uid ?? ""
    }

    /// Keeps the built-in microphone unless the user opted into external ones.
    /// A wired or USB headset mic sits next to the candidate, not the interviewer.
    private func applyPreferredInput(_ session: AVAudioSession) {
        if UserDefaults.standard.bool(forKey: Self.useExternalMicrophoneKey) {
            if session.preferredInput != nil { try? session.setPreferredInput(nil) }
            return
        }
        guard let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else { return }
        let current = session.currentRoute.inputs.first
        guard current?.uid != builtIn.uid || session.preferredInput?.uid != builtIn.uid else { return }
        try? session.setPreferredInput(builtIn)
    }

    private func startEngine() throws {
        // Release the old engine first, so a failed setup never leaves it
        // running while the state says capture is down.
        teardownEngine()
        try configureSession()
        if !sinkNodeUnusable {
            do {
                try startGraph(useSinkNode: true)
                return
            } catch {
                try startGraph(useSinkNode: false)
                // The tap works where the sink node did not.
                recordSinkNodeFailure(decisive: false)
                return
            }
        }
        try startGraph(useSinkNode: false)
    }

    /// Builds and starts a new engine. A sink node receives audio at the I/O
    /// buffer size (about 20 ms); an input tap delivers blocks of 100 ms or more.
    private func startGraph(useSinkNode: Bool) throws {
        teardownEngine()
        let generation = UUID()
        captureGeneration = generation
        let engine = AVAudioEngine()
        audioEngine = engine
        do {
            let input = engine.inputNode
            let inputFormat = input.outputFormat(forBus: 0)
            guard inputFormat.sampleRate.isFinite, inputFormat.sampleRate > 0,
                  inputFormat.channelCount > 0 else {
                throw AudioCaptureError.engineSetupFailed("no microphone input is available")
            }
            let processor = try AudioBufferProcessor(
                inputFormat: inputFormat,
                sampleRate: targetSampleRate,
                onAudio: onAudioBuffer ?? { _ in },
                onFailure: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.captureGeneration == generation, self.isCapturing else { return }
                        self.restart(.conversionFailed)
                    }
                }
            )
            self.processor = processor
            if useSinkNode {
                // A sink node does not convert formats; it receives the input format.
                let sink = processor.makeSinkNode()
                engine.attach(sink)
                engine.connect(input, to: sink, format: inputFormat)
                sinkNode = sink
            } else {
                // Tap frame counts use the device's actual sample rate, not 16 kHz.
                let nativeFrames = AVAudioFrameCount(inputFormat.sampleRate * bufferDurationSeconds)
                input.installTap(onBus: 0, bufferSize: max(256, nativeFrames), format: inputFormat,
                                 block: processor.makeTapBlock())
                tapInstalled = true
            }
            // The engine stops itself when the hardware format or route changes.
            // Without this observer capture would go silent while showing Listening.
            engineToken = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.captureGeneration == generation, self.wantsCapture else { return }
                    self.scheduleRestart(.engineReconfigured)
                }
            }
            engine.prepare()
            do {
                try engine.start()
            } catch {
                throw AudioCaptureError.engineSetupFailed("the audio engine did not start")
            }
        } catch {
            teardownEngine()
            throw error
        }
        isCapturing = true
        healthySince = .now
        startMonitoring(generation)
    }

    /// One long-lived task at 10 Hz: level meter, drop reports and stall detection.
    private func startMonitoring(_ generation: UUID) {
        levelTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, self.captureGeneration == generation, let processor = self.processor else { return }
                self.audioLevel = processor.currentLevel
                if processor.takeDroppedCount() > 0 { self.reportDroppedAudio() }
                if let since = self.healthySince, since.duration(to: .now) >= Self.healthyPeriod {
                    self.healthySince = nil
                    self.restartTimes.removeAll()
                    self.retryAttempt = 0
                }
                if processor.timeSinceLastCommit > Self.stallTimeout {
                    // A sink node that never delivered audio is not used again on this input.
                    if self.sinkNode != nil, !processor.hasReceivedAudio { self.recordSinkNodeFailure(decisive: true) }
                    self.restart(.stalled)
                    return
                }
            }
        }
    }

    private func reportDroppedAudio() {
        let now = ContinuousClock.now
        if let last = lastDropReport, last.duration(to: now) < Self.dropReportInterval { return }
        lastDropReport = now
        onAudioDropped?()
    }

    /// Releases the engine without changing the owner's intent to capture or
    /// deactivating the audio session.
    private func teardownEngine() {
        // Invalidate pending processing and error callbacks before releasing the microphone.
        captureGeneration = UUID()
        isCapturing = false
        healthySince = nil
        levelTask?.cancel()
        levelTask = nil
        if let engineToken {
            NotificationCenter.default.removeObserver(engineToken)
            self.engineToken = nil
        }
        if let engine = audioEngine {
            // Stop before detaching. The sink block holds the processor, so its
            // slot memory outlives any render call still in flight.
            engine.stop()
            if tapInstalled { engine.inputNode.removeTap(onBus: 0) }
            if let sinkNode { engine.detach(sinkNode) }
        }
        tapInstalled = false
        sinkNode = nil
        processor?.stop()
        processor = nil
        audioEngine = nil
        audioLevel = 0
    }

    private func cancelPendingAttempts() {
        restartTask?.cancel()
        restartTask = nil
        retryTask?.cancel()
        retryTask = nil
    }

    // MARK: Recovery

    /// Debounces bursts of route and configuration notifications into one restart.
    private func scheduleRestart(_ cause: RestartCause) {
        restartTask?.cancel()
        restartTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard let self else { return }
            self.restartTask = nil
            self.restart(cause)
        }
    }

    private func restart(_ cause: RestartCause) {
        guard wantsCapture, !isInterrupted else { return }
        // While recovering, any trigger is a chance to retry and does not use the budget.
        guard !isRecovering else {
            attemptRecovery()
            return
        }
        // A stall and a debounced route change can coincide; restart once.
        cancelPendingAttempts()
        let now = ContinuousClock.now
        restartTimes.removeAll { $0.duration(to: now) > .seconds(60) }
        guard restartTimes.count < Self.maximumRestartsPerMinute else {
            // Cool down instead of churning; the backoff starts at the second delay.
            teardownEngine()
            retryAttempt = max(retryAttempt, 1)
            noteCaptureDown("The microphone stopped repeatedly, so listening is paused.")
            scheduleRetry()
            return
        }
        restartTimes.append(now)
        do {
            try startEngine()
            onRecovered?(message(for: cause))
        } catch {
            guard !recordPermissionRevoked else {
                failPermanently()
                return
            }
            // The new route may not be ready yet; the first retry comes quickly.
            noteCaptureDown("The microphone could not restart.")
            scheduleRetry()
        }
    }

    private func message(for cause: RestartCause) -> String {
        switch cause {
        case .routeChanged:
            return inputName.isEmpty
                ? "The audio route changed, and listening resumed."
                : "The audio route changed, and listening resumed on \(inputName)."
        case .engineReconfigured:
            return "The audio input was reconfigured, and listening resumed."
        case .mediaServicesReset:
            return "iOS restarted its audio services, and listening resumed."
        case .stalled:
            return "Microphone input stopped arriving, so listening was restarted."
        case .conversionFailed:
            return "Audio conversion failed, so listening was restarted."
        }
    }

    /// One automatic attempt to bring capture back. It never ends capture: on
    /// failure the state stays interrupted or recovering and a retry is
    /// scheduled. It does not use the restart budget.
    private func attemptRecovery() {
        guard wantsCapture, !isCapturing else { return }
        cancelPendingAttempts()
        // Activating this non-mixable session would cut off another app's call
        // or audio, so wait while one is playing.
        if AVAudioSession.sharedInstance().secondaryAudioShouldBeSilencedHint {
            noteCaptureDown("Another app is using audio, so listening is paused.")
            scheduleRetry()
            return
        }
        do {
            try startEngine()
        } catch {
            guard !recordPermissionRevoked else {
                failPermanently()
                return
            }
            noteCaptureDown("The microphone could not restart.")
            scheduleRetry()
            return
        }
        let wasInterrupted = isInterrupted
        isInterrupted = false
        isRecovering = false
        if wasInterrupted {
            onInterruption?(false)
        } else {
            onRecovered?("The microphone is working again, and listening resumed.")
        }
    }

    /// Retries with backoff. Engine recovery also retries in the background,
    /// where the session is still active; iOS may refuse to start recording
    /// there, and a refused attempt only backs off further. Interruption probes
    /// run only while the app is active; `.ended`, the connection becoming
    /// ready and `resumeIfNeeded()` cover the background.
    private func scheduleRetry() {
        retryTask?.cancel()
        let delays = Self.retryDelays
        let delay = delays[min(retryAttempt, delays.count - 1)]
        retryAttempt += 1
        retryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self else { return }
            self.retryTask = nil
            if self.isInterrupted, UIApplication.shared.applicationState != .active { return }
            self.attemptRecovery()
        }
    }

    /// Marks capture as down and retrying. An interruption keeps its own state.
    private func noteCaptureDown(_ message: String) {
        guard !isInterrupted, !isRecovering else { return }
        isRecovering = true
        onRecovering?(message)
    }

    private var recordPermissionRevoked: Bool {
        AVAudioApplication.shared.recordPermission != .granted
    }

    private func failPermanently() {
        stopCapture()
        onError?(AudioCaptureError.microphonePermissionDenied)
    }

    // MARK: System notifications

    private func interruptionBegan(appWasSuspended: Bool) {
        cancelPendingAttempts()
        teardownEngine()
        if appWasSuspended {
            // Delivered on resume for a session deactivated while the app was
            // suspended. No .ended follows, so treat it as a restart request.
            attemptRecovery()
            return
        }
        isRecovering = false
        if !isInterrupted {
            isInterrupted = true
            onInterruption?(true)
        }
        // .ended is not guaranteed. Probe later while the app is active; the
        // other-audio check keeps a probe from cutting off a call.
        retryAttempt = max(retryAttempt, 1)
        scheduleRetry()
    }

    private func interruptionEnded() {
        guard !isCapturing else { return }
        // Resume even without .shouldResume: the owner asked to listen, and an
        // interview should continue after a declined call.
        cancelPendingAttempts()
        restartTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard let self else { return }
            self.restartTask = nil
            self.attemptRecovery()
        }
    }

    private func routeChanged(_ reason: AVAudioSession.RouteChangeReason) {
        guard wantsCapture, !isInterrupted else { return }
        let session = AVAudioSession.sharedInstance()
        let deviceChanged = reason == .newDeviceAvailable || reason == .oldDeviceUnavailable
        // Only physical device changes re-pin the input, so pinning cannot loop.
        if deviceChanged { applyPreferredInput(session) }
        if isCapturing {
            // Same microphone: engine reconfiguration and the stall check cover the rest.
            if let current = session.currentRoute.inputs.first, current.uid == inputUID { return }
        } else if !deviceChanged {
            // Capture is down with a restart or retry pending. Configuration
            // changes can come from those attempts and must not bypass the backoff.
            return
        }
        scheduleRestart(.routeChanged)
    }

    private func mediaServicesWereReset() {
        guard wantsCapture else { return }
        // Every audio object is invalid after a reset, and any interruption is over.
        isInterrupted = false
        cancelPendingAttempts()
        teardownEngine()
        scheduleRestart(.mediaServicesReset)
    }

    private func registerNotifications() {
        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            let reason = notification.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
            MainActor.assumeIsolated {
                guard let self, self.wantsCapture else { return }
                switch type {
                case .began:
                    self.interruptionBegan(appWasSuspended: reason == AudioCaptureService.appWasSuspendedReason)
                case .ended:
                    self.interruptionEnded()
                @unknown default:
                    break
                }
            }
        })
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
            // .categoryChange and .override come from this app's own session changes.
            guard [.oldDeviceUnavailable, .newDeviceAvailable, .routeConfigurationChange,
                   .noSuitableRouteForCategory].contains(reason) else { return }
            MainActor.assumeIsolated {
                self?.routeChanged(reason)
            }
        })
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.mediaServicesWereReset()
            }
        })
    }
}

/// The audio I/O thread (sink node) or the tap thread is the sole producer, and
/// the processing queue the sole consumer. The producer only copies into slot
/// memory preallocated at init and publishes with a release store: no
/// allocation, lock, Objective-C call, logging or task creation. The consumer
/// polls every 10 ms, converts to PCM16 and emits 80 ms chunks. Buffers that
/// cannot be processed in time are dropped and counted, never fatal: a few
/// milliseconds of missing audio does not justify stopping an interview.
nonisolated private final class AudioBufferProcessor: @unchecked Sendable {
    private static let defaultSlotCount = 32
    /// Audio this late would arrive after newer speech.
    private static let staleNanoseconds: UInt64 = 500_000_000

    private let queue = DispatchQueue(label: "InterviewPilot.audio.processing", qos: .userInteractive)
    private let timer: DispatchSourceTimer
    private let converter: AVAudioConverter
    private let output: AVAudioPCMBuffer
    private let slotBuffers: [AVAudioPCMBuffer]
    private let onAudio: @Sendable (Data) -> Void
    private let onFailure: @Sendable () -> Void
    private let chunkBytes: Int
    // Read by the producer: plain values and memory fixed at init.
    private let slotCount: Int
    private let slotFrames: Int
    private let bufferCount: Int
    private let bytesPerFrame: Int
    /// Data pointer of each slot's buffers, indexed slot * bufferCount + buffer.
    private let slotData: UnsafeMutablePointer<UnsafeMutableRawPointer>
    private let slotFrameCounts: UnsafeMutablePointer<UInt32>
    private let slotCommitTimes: UnsafeMutablePointer<UInt64>
    private let createdNanoseconds: UInt64
    private let writeIndex = Atomic<UInt64>(0)
    private let readIndex = Atomic<UInt64>(0)
    private let active = Atomic<Bool>(true)
    private let inputWasProvided = Atomic<Bool>(false)
    private let level = Atomic<Float>(0)
    private let lastCommitNanoseconds: Atomic<UInt64>
    private let droppedCount = Atomic<UInt64>(0)
    // Only the consumer queue touches this storage.
    private var pendingPCM = Data()

    init(
        inputFormat: AVAudioFormat,
        sampleRate: Double,
        onAudio: @escaping @Sendable (Data) -> Void,
        onFailure: @escaping @Sendable () -> Void
    ) throws {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate,
                                         channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: inputFormat, to: format) else {
            throw AudioCaptureError.engineSetupFailed("the microphone format cannot be converted to PCM16")
        }
        // 400 ms is the largest block an input tap delivers. Larger blocks are
        // split across slots rather than dropped.
        let frames = max(8_192, Int((inputFormat.sampleRate * 0.4).rounded(.up)))
        let outputCapacity = AVAudioFrameCount((Double(frames) * sampleRate / inputFormat.sampleRate).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: outputCapacity) else {
            throw AudioCaptureError.engineSetupFailed("audio buffers could not be allocated")
        }
        let slotCount = Self.defaultSlotCount
        let bytesPerFrame = Int(inputFormat.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0 else {
            throw AudioCaptureError.engineSetupFailed("the microphone buffer layout is not supported")
        }
        var buffers: [AVAudioPCMBuffer] = []
        var pointers: [UnsafeMutableRawPointer] = []
        // 32 slots: about 640 ms of headroom at the 20 ms I/O buffer size.
        for _ in 0..<slotCount {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(frames)) else {
                throw AudioCaptureError.engineSetupFailed("audio buffers could not be allocated")
            }
            // At full length each mDataByteSize reports the usable capacity.
            buffer.frameLength = buffer.frameCapacity
            for channel in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
                guard let data = channel.mData, Int(channel.mDataByteSize) >= frames * bytesPerFrame else {
                    throw AudioCaptureError.engineSetupFailed("the microphone buffer layout is not supported")
                }
                pointers.append(data)
            }
            buffer.frameLength = 0
            buffers.append(buffer)
        }
        let bufferCount = pointers.count / slotCount
        guard bufferCount > 0, pointers.count == bufferCount * slotCount else {
            throw AudioCaptureError.engineSetupFailed("the microphone buffer layout is not supported")
        }

        let slotData = UnsafeMutablePointer<UnsafeMutableRawPointer>.allocate(capacity: pointers.count)
        slotData.initialize(from: pointers, count: pointers.count)
        let frameCounts = UnsafeMutablePointer<UInt32>.allocate(capacity: slotCount)
        frameCounts.initialize(repeating: 0, count: slotCount)
        let commitTimes = UnsafeMutablePointer<UInt64>.allocate(capacity: slotCount)
        commitTimes.initialize(repeating: 0, count: slotCount)
        let now = DispatchTime.now().uptimeNanoseconds

        self.converter = converter
        self.output = output
        self.slotBuffers = buffers
        self.slotCount = slotCount
        self.slotFrames = frames
        self.bufferCount = bufferCount
        self.bytesPerFrame = bytesPerFrame
        self.slotData = slotData
        self.slotFrameCounts = frameCounts
        self.slotCommitTimes = commitTimes
        self.createdNanoseconds = now
        self.lastCommitNanoseconds = Atomic<UInt64>(now)
        self.chunkBytes = Int(sampleRate * DeepgramProtocol.audioChunkSeconds) * MemoryLayout<Int16>.size
        self.onAudio = onAudio
        self.onFailure = onFailure
        timer = DispatchSource.makeTimerSource(flags: [], queue: queue)
        pendingPCM.reserveCapacity(Int(outputCapacity) * 2 + chunkBytes)
        // Polling keeps the I/O thread free of dispatch calls.
        timer.setEventHandler { [weak self] in self?.drain() }
        timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
        timer.activate()
    }

    deinit {
        timer.cancel()
        slotData.deinitialize(count: slotCount * bufferCount)
        slotData.deallocate()
        slotFrameCounts.deallocate()
        slotCommitTimes.deallocate()
    }

    var currentLevel: Float { level.load(ordering: .relaxed) }

    /// Time since the producer last committed audio to the ring.
    var timeSinceLastCommit: Duration {
        let last = lastCommitNanoseconds.load(ordering: .relaxed)
        let now = DispatchTime.now().uptimeNanoseconds
        return now > last ? .nanoseconds(Int64(now - last)) : .zero
    }

    var hasReceivedAudio: Bool {
        lastCommitNanoseconds.load(ordering: .relaxed) != createdNanoseconds
    }

    /// Returns the number of drops since the last call and resets it.
    func takeDroppedCount() -> UInt64 {
        droppedCount.exchange(0, ordering: .relaxed)
    }

    func makeSinkNode() -> AVAudioSinkNode {
        AVAudioSinkNode { [self] _, frameCount, bufferList in
            self.receive(frameCount: frameCount, bufferList: bufferList)
            return 0
        }
    }

    func makeTapBlock() -> AVAudioNodeTapBlock {
        { [self] buffer, _ in
            self.receive(frameCount: buffer.frameLength, bufferList: buffer.audioBufferList)
        }
    }

    /// Runs on the real-time I/O thread: memcpy, plain stores and atomics only.
    private func receive(frameCount: AVAudioFrameCount, bufferList: UnsafePointer<AudioBufferList>) {
        guard active.load(ordering: .relaxed), frameCount > 0 else { return }
        let frames = Int(frameCount)
        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
        guard source.count == bufferCount else {
            recordDrop()
            return
        }
        for index in 0..<bufferCount {
            guard source[index].mData != nil, Int(source[index].mDataByteSize) >= frames * bytesPerFrame else {
                recordDrop()
                return
            }
        }
        let needed = UInt64((frames + slotFrames - 1) / slotFrames)
        let write = writeIndex.load(ordering: .relaxed)
        let read = readIndex.load(ordering: .acquiring)
        // Not enough free slots: the consumer is behind. Drop this block.
        guard write &- read &+ needed <= UInt64(slotCount) else {
            recordDrop()
            return
        }
        let now = DispatchTime.now().uptimeNanoseconds
        var next = write
        var offset = 0
        while offset < frames {
            let count = min(slotFrames, frames - offset)
            let slot = Int(next % UInt64(slotCount))
            let destinations = slotData + slot * bufferCount
            for index in 0..<bufferCount {
                if let data = source[index].mData {
                    destinations[index].copyMemory(from: data + offset * bytesPerFrame,
                                                   byteCount: count * bytesPerFrame)
                }
            }
            slotFrameCounts[slot] = UInt32(count)
            slotCommitTimes[slot] = now
            next &+= 1
            offset += count
        }
        writeIndex.store(next, ordering: .releasing)
        lastCommitNanoseconds.store(now, ordering: .relaxed)
    }

    private func recordDrop() {
        droppedCount.wrappingAdd(1, ordering: .relaxed)
    }

    func stop() {
        active.store(false, ordering: .releasing)
        level.store(0, ordering: .relaxed)
        timer.cancel()
    }

    private func fail() {
        if active.exchange(false, ordering: .acquiringAndReleasing) {
            onFailure()
        }
    }

    private func drain() {
        while active.load(ordering: .acquiring) {
            let read = readIndex.load(ordering: .relaxed)
            guard read != writeIndex.load(ordering: .acquiring) else { return }
            let slot = Int(read % UInt64(slotCount))
            let committedAt = slotCommitTimes[slot]
            let now = DispatchTime.now().uptimeNanoseconds
            // Audio this late would arrive after newer speech; drop it instead.
            guard now <= committedAt || now - committedAt < Self.staleNanoseconds else {
                readIndex.store(read &+ 1, ordering: .releasing)
                recordDrop()
                continue
            }
            slotBuffers[slot].frameLength = slotFrameCounts[slot]
            inputWasProvided.store(false, ordering: .relaxed)
            var error: NSError?
            output.frameLength = 0
            // Conversion is synchronous on this queue. The producer cannot reuse
            // this slot until readIndex advances after convert returns.
            let status = converter.convert(to: output, error: &error) { _, outStatus in
                guard !self.inputWasProvided.exchange(true, ordering: .relaxed) else {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                outStatus.pointee = .haveData
                return self.slotBuffers[slot]
            }
            readIndex.store(read &+ 1, ordering: .releasing)
            guard active.load(ordering: .acquiring) else { return }
            guard status != .error, error == nil else {
                fail()
                return
            }
            guard output.frameLength > 0, let samples = output.int16ChannelData?[0] else { continue }
            let count = Int(output.frameLength)
            var squared: Float = 0
            for index in 0..<count {
                let sample = Float(samples[index]) / 32_768
                squared += sample * sample
            }
            level.store(min(sqrt(squared / Float(count)) * 3, 1), ordering: .relaxed)
            pendingPCM.append(UnsafeBufferPointer(start: UnsafeRawPointer(samples).assumingMemoryBound(to: UInt8.self),
                                                 count: count * MemoryLayout<Int16>.size))
            var offset = pendingPCM.startIndex
            while pendingPCM.endIndex - offset >= chunkBytes {
                guard active.load(ordering: .acquiring) else { return }
                onAudio(pendingPCM.subdata(in: offset..<(offset + chunkBytes)))
                offset += chunkBytes
            }
            if offset > pendingPCM.startIndex { pendingPCM.removeSubrange(pendingPCM.startIndex..<offset) }
        }
    }
}
