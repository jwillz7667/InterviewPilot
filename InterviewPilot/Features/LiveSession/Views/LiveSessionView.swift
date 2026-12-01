import SwiftUI
import UIKit

struct LiveSessionView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: LiveSessionViewModel
    @State private var question = ""
    @State private var showingTranscript = false
    @State private var closing = false
    @State private var confirmCloseWithoutSave = false

    init(configuration: InterviewConfiguration, store: LocalInterviewStore) {
        _model = State(initialValue: LiveSessionViewModel(configuration: configuration, store: store))
    }

    private var isPractice: Bool { model.configuration.mode == .practice }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    status
                    contextCard
                    if let notice = model.notice {
                        Label(notice.text, systemImage: notice.kind == .error ? "exclamationmark.triangle" : "info.circle")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("sessionNotice")
                    }
                    if let error = model.saveError {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            ShareLink(item: TranscriptExport(interview: model.snapshot()), preview: SharePreview("Interview transcript")) {
                                Label("Export transcript", systemImage: "square.and.arrow.up")
                            }
                        }
                    }
                    answerCard
                    controls
                    typedQuestion
                    if !model.messages.isEmpty {
                        DisclosureGroup("Conversation (\(model.messages.count) messages)", isExpanded: $showingTranscript) {
                            LazyVStack(alignment: .leading, spacing: 16) {
                                ForEach(model.messages) { message in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(message.role == .user ? (isPractice ? "YOU" : "HEARD") : (isPractice ? "INTERVIEWER" : "SUGGESTION"))
                                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                        Text(message.content).textSelection(.enabled)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }.padding(.top, 12)
                        }
                    }
                    Text(isPractice
                         ? "Audio comes from this device’s microphone. Answer out loud or type, and ask for feedback any time."
                         : "Audio comes from this device’s microphone. Place it where it can hear the interviewer. Your own answers are recognized and ignored, so the last suggestion stays on screen while you speak.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(isPractice ? "Practice interview" : "Live interview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { Task { await close() } }.disabled(closing)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: TranscriptExport(interview: model.snapshot()), preview: SharePreview("Interview transcript")) {
                        Image(systemName: "square.and.arrow.up")
                    }
                        .disabled(model.messages.isEmpty)
                        .accessibilityLabel("Export transcript")
                }
            }
            .task { await model.start() }
            .sensoryFeedback(.impact(weight: .light), trigger: model.answerRevision)
            .onChange(of: model.answerRevision) { _, _ in
                UIAccessibility.post(notification: .announcement, argument: model.announcement ?? "New suggestion")
            }
            .onChange(of: model.rejectedQuestion) { _, text in
                if !text.isEmpty { question = text; model.rejectedQuestion = "" }
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .background: model.enteredBackground()
                case .active: Task { await model.becameActive() }
                default: break
                }
            }
            .onDisappear { model.pause() }
            .confirmationDialog("The transcript has not been saved. Export it before closing.", isPresented: $confirmCloseWithoutSave, titleVisibility: .visible) {
                Button("Keep session open", role: .cancel) {}
                Button("Close without saving", role: .destructive) { dismiss() }
            }
        }
        .interactiveDismissDisabled()
    }

    private var status: some View {
        HStack {
            Circle().fill(model.audio.isCapturing ? Color.green : Color.orange).frame(width: 9, height: 9)
            Text(model.connectionLabel).font(.subheadline.weight(.semibold))
            Spacer()
            ElapsedTimeLabel(model: model)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("connectionStatus")
    }

    private var contextCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(model.configuration.role.isEmpty ? "Interview context" : model.configuration.role)
                .font(.headline)
            if !model.configuration.company.isEmpty { Text(model.configuration.company).foregroundStyle(.secondary) }
            HStack(spacing: 16) {
                Label(model.configuration.resume.isEmpty ? "No resume" : "Resume included", systemImage: "doc.text")
                Label(model.configuration.jobDescription.isEmpty ? "No job description" : "Role context included", systemImage: "briefcase")
            }.font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding().background(.background, in: RoundedRectangle(cornerRadius: 16))
    }

    private var answerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(isPractice ? "INTERVIEWER" : "YOUR RESPONSE")
                    .font(.caption.weight(.bold)).tracking(1).foregroundStyle(.secondary)
                Spacer()
                if model.isThinking { ProgressView().controlSize(.small).accessibilityLabel("Generating response") }
            }
            if !isPractice, !model.answeredQuestion.isEmpty, !model.latestAnswer.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Answer for").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(model.answeredQuestion).font(.subheadline).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("answeredQuestion")
            }
            Text(model.latestAnswer.isEmpty
                 ? (isPractice ? "The first question will appear here." : "Your response will appear here as soon as Deepgram returns it.")
                 : model.latestAnswer)
                .font(.title3).lineSpacing(5).textSelection(.enabled)
                .foregroundStyle(model.latestAnswer.isEmpty ? .secondary : .primary)
                .frame(maxWidth: .infinity, minHeight: 180, alignment: .topLeading)
                .accessibilityIdentifier("latestAnswer")
            if !model.latestHeard.isEmpty, model.latestHeard != model.answeredQuestion {
                Label("Heard: \(model.latestHeard)", systemImage: model.userIsSpeaking ? "waveform" : "ear")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("latestHeard")
            }
            if !isPractice, !model.latestAnswer.isEmpty, model.isRunning {
                HStack {
                    ForEach(AnswerFollowUp.allCases) { followUp in
                        Button(followUp.title) { Task { await model.requestFollowUp(followUp) } }
                            .buttonStyle(.bordered).controlSize(.small)
                            .disabled(!model.canSendManualInput)
                    }
                }
            }
            if let latency = model.currentResponseLatencyMS {
                Text(String(format: "First text: %.2f s after the confirmed input", latency / 1_000))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .background(.background, in: RoundedRectangle(cornerRadius: 20))
    }

    private var controls: some View {
        VStack(spacing: 12) {
            if model.isRunning {
                HStack {
                    Button {
                        Task { await model.setMicrophoneEnabled(!model.microphoneEnabled) }
                    } label: {
                        Label(model.microphoneEnabled ? "Mute mic" : "Enable mic",
                              systemImage: model.microphoneEnabled ? "mic.slash" : "mic")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    Button { model.pause(reason: "Paused. Resume keeps your interview context.") } label: {
                        Label("Pause", systemImage: "pause.fill").frame(maxWidth: .infinity)
                    }.buttonStyle(.bordered)
                }
                if !isPractice {
                    Button { Task { await model.answerNow() } } label: {
                        Label(model.isSpeechInProgress || !model.lastTurnUnanswered ? "Answer now" : "Answer last question",
                              systemImage: "bolt.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!model.canAnswerNow)
                    .accessibilityHint("Generates the answer immediately instead of waiting for the interviewer to finish")
                }
                MicLevelMeter(audio: model.audio)
            } else {
                HStack {
                    Button { Task { await model.start(useMicrophone: true) } } label: {
                        Label("Resume listening", systemImage: "mic.fill").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent)
                    Button { Task { await model.start(useMicrophone: false) } } label: {
                        Text("Text only").frame(maxWidth: .infinity)
                    }.buttonStyle(.bordered)
                }.disabled(model.isStarting)
            }
        }
    }

    private var typedQuestion: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(isPractice ? "Type your answer or request feedback" : "Type a question")
                .font(.subheadline.weight(.semibold))
            TextField("Enter text…", text: $question, axis: .vertical)
                .lineLimit(2...6).textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("manualQuestion")
            Button {
                let submitted = question
                Task {
                    if await model.sendQuestion(submitted), question == submitted { question = "" }
                }
            } label: {
                Label("Send", systemImage: "arrow.up.circle.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!model.canSendManualInput || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func close() async {
        closing = true
        await model.finish()
        closing = false
        if model.saveError != nil { confirmCloseWithoutSave = true }
        else { dismiss() }
    }
}

/// Re-renders once a second without invalidating the whole session view.
private struct ElapsedTimeLabel: View {
    let model: LiveSessionViewModel
    var body: some View {
        Text(Duration.seconds(model.elapsedSeconds).formatted(.time(pattern: .hourMinuteSecond)))
            .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
    }
}

/// The only view that observes the 10 Hz microphone level.
private struct MicLevelMeter: View {
    let audio: AudioCaptureService
    var body: some View {
        ProgressView(value: Double(audio.audioLevel), total: 1)
            .tint(.green).accessibilityLabel("Microphone input level")
    }
}

/// Builds the export text only when the user actually shares.
struct TranscriptExport: Transferable {
    let interview: SavedInterview
    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(exporting: { (export: TranscriptExport) in export.interview.exportText })
    }
}
