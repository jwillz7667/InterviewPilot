import Foundation
import Observation

nonisolated enum LocalInterviewStoreError: LocalizedError {
    case unreadableStore, tooManyProfiles, fileTooLarge, sessionTooLarge, missingBackup
    var errorDescription: String? {
        switch self {
        case .unreadableStore: "The saved data could not be opened. Restore a backup or start a new local store before saving. The original file has been kept."
        case .tooManyProfiles: "The local limit is 50 profiles. Delete a profile before creating another."
        case .fileTooLarge: "This item is too large to save on the device. Export it, then delete older content and retry."
        case .sessionTooLarge: "A session is too large to save on this device. Export it from History, then delete it."
        case .missingBackup: "No readable backup is available."
        }
    }
}

/// Local persistence.
///
/// Layout (version 2):
/// - `personal-workspace.json`: profiles and the setup draft, with a verified
///   `.backup` of the previous version.
/// - `sessions/<id>.json`: one file per interview.
///
/// `init` does no file work. `load()` reads everything off the main actor, and
/// every write waits for that load, so unread data is never overwritten.
/// A live interview checkpoints only its own file, so the cost of a save does
/// not grow with the number of past sessions. Version 1 files (sessions inside
/// the workspace file) are migrated after loading: session files are written
/// before the workspace file drops them, so a crash cannot lose data.
@MainActor @Observable
final class LocalInterviewStore {
    private(set) var profiles: [CandidateProfile] = []
    private(set) var sessions: [SavedInterview] = []
    private(set) var draft = InterviewConfiguration()
    /// Non-blocking advice, for example many saved sessions.
    private(set) var storageNotice: String?
    private(set) var requiresRecovery = false
    private(set) var hasBackup = false
    private(set) var isSaving = false
    /// False until `load()` has read the saved files.
    private(set) var isLoaded = false

    // What is still unsaved. The warning is derived from this, so a later
    // successful write of something else cannot hide an earlier failure.
    private var workspaceDirty = false
    private var failedSessionIDs: Set<UUID> = []
    private var oversizedSessionIDs: Set<UUID> = []
    private var failedDeletes: Set<UUID> = []
    private var lastFailure: String?

    nonisolated static let maximumProfiles = 50
    /// Above this count saving still works; the user is advised to clean up.
    nonisolated static let recommendedMaximumSessions = 200
    nonisolated static let maximumWorkspaceBytes = 8 * 1024 * 1024
    nonisolated static let maximumSessionBytes = 16 * 1024 * 1024

    /// Replaceable in tests to simulate a failed delete.
    @ObservationIgnored var removeFile: @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }

    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private let sessionsDirectory: URL
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var pendingWrite: Task<Void, Error>?
    @ObservationIgnored private var inFlightWrites = 0
    /// Marks the latest write per target; only that write's outcome sets dirty state.
    @ObservationIgnored private var writeMarker = 0
    @ObservationIgnored private var latestWorkspaceWrite = 0
    @ObservationIgnored private var latestSessionWrite: [UUID: Int] = [:]
    @ObservationIgnored private var needsMigration = false
    /// The workspace file on disk is known to be decodable (read or written by
    /// this process), so it can become the backup without decoding it again.
    @ObservationIgnored private var workspaceFileVerified = false

    nonisolated struct Snapshot: Codable, Sendable {
        var version = 2
        var profiles: [CandidateProfile]
        /// Present only in version 1 files.
        var sessions: [SavedInterview]?
        var draft: InterviewConfiguration
    }

    private nonisolated struct LoadedContents: Sendable {
        var profiles: [CandidateProfile] = []
        var draft = InterviewConfiguration()
        var sessions: [SavedInterview] = []
        var workspaceVerified = false
        var workspaceUnreadable = false
        var needsMigration = false
        var unreadableSessionFiles = 0
        var hasBackup = false
    }

    init(fileURL: URL? = nil) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        self.fileURL = fileURL ?? base.appendingPathComponent("InterviewPilot", isDirectory: true).appendingPathComponent("personal-workspace.json")
        sessionsDirectory = self.fileURL.deletingLastPathComponent().appendingPathComponent("sessions", isDirectory: true)
    }

    /// Shown while anything is unsaved or the workspace file needs recovery.
    var errorMessage: String? {
        if requiresRecovery { return LocalInterviewStoreError.unreadableStore.localizedDescription }
        var parts: [String] = []
        if workspaceDirty || !failedDeletes.isEmpty || !failedSessionIDs.subtracting(oversizedSessionIDs).isEmpty {
            let detail = lastFailure.map { " \($0)" } ?? ""
            parts.append("Changes are still in memory and could not be saved. Retry before closing the app.\(detail)")
        }
        if !oversizedSessionIDs.isEmpty {
            parts.append(LocalInterviewStoreError.sessionTooLarge.localizedDescription)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    // MARK: Loading

    /// Reads the saved files off the main actor. Calling it again waits for the same load.
    func load() async {
        await loading().value
    }

    private func loading() -> Task<Void, Never> {
        if let loadTask { return loadTask }
        let workspaceURL = fileURL
        let directory = sessionsDirectory
        let task = Task { @MainActor in
            let contents = await Task.detached(priority: .userInitiated) {
                Self.readContents(workspaceURL: workspaceURL, sessionsDirectory: directory)
            }.value
            self.apply(contents)
        }
        loadTask = task
        return task
    }

    private func ensureLoaded() async {
        guard !isLoaded else { return }
        await loading().value
    }

    private func apply(_ contents: LoadedContents) {
        profiles = contents.profiles
        draft = contents.draft
        sessions = contents.sessions
        hasBackup = contents.hasBackup
        requiresRecovery = contents.workspaceUnreadable
        workspaceFileVerified = contents.workspaceVerified
        needsMigration = contents.needsMigration
        if contents.unreadableSessionFiles > 0 {
            storageNotice = contents.unreadableSessionFiles == 1
                ? "One saved session could not be read and was set aside."
                : "\(contents.unreadableSessionFiles) saved sessions could not be read and were set aside."
        }
        updateSessionCountNotice()
        isLoaded = true
        if needsMigration, !requiresRecovery {
            Task { [weak self] in try? await self?.persistWorkspace() }
        }
    }

    // MARK: Profiles and draft

    func saveProfile(_ profile: CandidateProfile) async throws {
        await ensureLoaded()
        try assertWritable()
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        } else {
            guard profiles.count < Self.maximumProfiles else { throw LocalInterviewStoreError.tooManyProfiles }
            profiles.append(profile)
        }
        try await persistWorkspace()
    }

    func deleteProfile(_ id: UUID) async throws {
        await ensureLoaded()
        try assertWritable()
        profiles.removeAll { $0.id == id }
        if draft.profileID == id { draft.profileID = nil }
        try await persistWorkspace()
    }

    func saveDraft(_ configuration: InterviewConfiguration) async throws {
        await ensureLoaded()
        try assertWritable()
        draft = configuration
        try await persistWorkspace()
    }

    // MARK: Sessions

    /// Upserts one interview. Never blocked by the number of saved sessions:
    /// a live interview must always be able to checkpoint.
    func saveSession(_ session: SavedInterview) async throws {
        await ensureLoaded()
        if let index = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[index] = session
        } else {
            sessions.insert(session, at: 0)
            sessions.sort { $0.startedAt > $1.startedAt }
            updateSessionCountNotice()
        }
        failedDeletes.remove(session.id)
        try await writeSession(session)
    }

    func deleteSession(_ id: UUID) async throws {
        await ensureLoaded()
        sessions.removeAll { $0.id == id }
        updateSessionCountNotice()
        failedSessionIDs.remove(id)
        oversizedSessionIDs.remove(id)
        try await removeSessionFile(id)
        // A version 1 workspace may still embed the deleted session.
        if needsMigration, !requiresRecovery { try await persistWorkspace() }
    }

    // MARK: Recovery

    /// Rewrites every unsaved session, retries failed deletes, then saves the workspace.
    func retrySave() async throws {
        await ensureLoaded()
        var firstError: Error?
        for id in Array(failedDeletes) {
            do { try await removeSessionFile(id) } catch { firstError = firstError ?? error }
        }
        for id in Array(failedSessionIDs) {
            guard let session = sessions.first(where: { $0.id == id }) else {
                failedSessionIDs.remove(id)
                oversizedSessionIDs.remove(id)
                continue
            }
            do { try await writeSession(session) } catch { firstError = firstError ?? error }
        }
        if !requiresRecovery {
            do { try await persistWorkspace() } catch { firstError = firstError ?? error }
        }
        if let firstError { throw firstError }
    }

    /// The old file is preserved before recovery; unreadable data is never overwritten.
    func restoreBackup() async throws {
        await ensureLoaded()
        let backupURL = fileURL.appendingPathExtension("backup")
        let snapshot: Snapshot
        do { snapshot = try await Task.detached(priority: .userInitiated) { try Self.read(backupURL) }.value }
        catch { throw LocalInterviewStoreError.missingBackup }
        try await preserveDamagedStore()
        profiles = snapshot.profiles
        draft = snapshot.draft
        if let embedded = snapshot.sessions {
            for session in embedded where !sessions.contains(where: { $0.id == session.id }) {
                sessions.append(session)
            }
            sessions.sort { $0.startedAt > $1.startedAt }
            needsMigration = !embedded.isEmpty
        }
        requiresRecovery = false
        workspaceFileVerified = false
        try await persistWorkspace()
    }

    func startFreshKeepingOriginal() async throws {
        await ensureLoaded()
        try await preserveDamagedStore()
        profiles = []
        draft = InterviewConfiguration()
        requiresRecovery = false
        workspaceFileVerified = false
        try await persistWorkspace()
    }

    private func preserveDamagedStore() async throws {
        guard requiresRecovery else { return }
        let url = fileURL
        try await Task.detached(priority: .utility) {
            let manager = FileManager.default
            if manager.fileExists(atPath: url.path) {
                let preserved = url.deletingPathExtension().appendingPathExtension("unreadable-\(UUID().uuidString).json")
                try manager.moveItem(at: url, to: preserved)
            }
        }.value
    }

    private func assertWritable() throws {
        if requiresRecovery { throw LocalInterviewStoreError.unreadableStore }
    }

    // MARK: Writing

    private func persistWorkspace() async throws {
        await ensureLoaded()
        try assertWritable()
        let migrating = needsMigration
        let migratedSessions = migrating ? sessions : []
        let snapshot = Snapshot(profiles: profiles, sessions: nil, draft: draft)
        let url = fileURL
        let directory = sessionsDirectory
        let verified = workspaceFileVerified
        let marker = nextWriteMarker()
        latestWorkspaceWrite = marker
        do {
            try await enqueueWrite {
                let manager = FileManager.default
                try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if migrating {
                    // Write every session file before the workspace stops embedding them.
                    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                    for session in migratedSessions {
                        let sessionURL = directory.appendingPathComponent("\(session.id.uuidString).json")
                        guard !manager.fileExists(atPath: sessionURL.path) else { continue }
                        try Self.writeProtected(try JSONEncoder().encode(session), to: sessionURL)
                    }
                }
                let data = try JSONEncoder().encode(snapshot)
                guard data.count <= Self.maximumWorkspaceBytes else { throw LocalInterviewStoreError.fileTooLarge }
                if manager.fileExists(atPath: url.path) {
                    // Only replace the backup with a file that can still be decoded.
                    if verified || (try? Self.read(url)) != nil {
                        try Self.writeProtected(try Data(contentsOf: url), to: url.appendingPathExtension("backup"))
                    }
                }
                try Self.writeProtected(data, to: url)
            }
        } catch {
            if latestWorkspaceWrite == marker {
                workspaceDirty = true
                lastFailure = error.localizedDescription
            }
            throw error
        }
        if latestWorkspaceWrite == marker { workspaceDirty = false }
        workspaceFileVerified = true
        if migrating { needsMigration = false }
        hasBackup = FileManager.default.fileExists(atPath: url.appendingPathExtension("backup").path)
    }

    private func writeSession(_ session: SavedInterview) async throws {
        let id = session.id
        let marker = nextWriteMarker()
        latestSessionWrite[id] = marker
        let url = sessionURL(id)
        let directory = sessionsDirectory
        do {
            try await enqueueWrite {
                let data = try JSONEncoder().encode(session)
                guard data.count <= Self.maximumSessionBytes else { throw LocalInterviewStoreError.sessionTooLarge }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try Self.writeProtected(data, to: url)
            }
        } catch {
            if latestSessionWrite[id] == marker {
                latestSessionWrite[id] = nil
                failedSessionIDs.insert(id)
                if case LocalInterviewStoreError.sessionTooLarge = error {
                    oversizedSessionIDs.insert(id)
                } else {
                    oversizedSessionIDs.remove(id)
                    lastFailure = error.localizedDescription
                }
            }
            throw error
        }
        if latestSessionWrite[id] == marker {
            latestSessionWrite[id] = nil
            failedSessionIDs.remove(id)
            oversizedSessionIDs.remove(id)
        }
    }

    private func removeSessionFile(_ id: UUID) async throws {
        let marker = nextWriteMarker()
        latestSessionWrite[id] = marker
        let url = sessionURL(id)
        let remove = removeFile
        do {
            try await enqueueWrite {
                if FileManager.default.fileExists(atPath: url.path) { try remove(url) }
            }
        } catch {
            if latestSessionWrite[id] == marker {
                latestSessionWrite[id] = nil
                failedDeletes.insert(id)
                lastFailure = error.localizedDescription
            }
            throw error
        }
        if latestSessionWrite[id] == marker {
            latestSessionWrite[id] = nil
            failedDeletes.remove(id)
        }
    }

    private func nextWriteMarker() -> Int {
        writeMarker += 1
        return writeMarker
    }

    /// Runs writes one at a time in call order, including after a failed write.
    private func enqueueWrite(_ operation: @escaping @Sendable () throws -> Void) async throws {
        let previous = pendingWrite
        inFlightWrites += 1
        isSaving = true
        let task = Task.detached(priority: .utility) {
            _ = try? await previous?.value
            try operation()
        }
        pendingWrite = task
        defer {
            inFlightWrites -= 1
            if inFlightWrites == 0 { isSaving = false }
        }
        try await task.value
    }

    private func sessionURL(_ id: UUID) -> URL {
        sessionsDirectory.appendingPathComponent("\(id.uuidString).json")
    }

    private func updateSessionCountNotice() {
        if sessions.count > Self.recommendedMaximumSessions {
            storageNotice = "You have \(sessions.count) saved sessions. Export and delete older ones to keep the app quick."
        } else if storageNotice?.hasPrefix("You have ") == true {
            storageNotice = nil
        }
    }

    // MARK: File access (off the main actor)

    nonisolated private static func readContents(workspaceURL: URL, sessionsDirectory: URL) -> LoadedContents {
        let manager = FileManager.default
        var contents = LoadedContents()
        contents.hasBackup = manager.fileExists(atPath: workspaceURL.appendingPathExtension("backup").path)
        var loaded: [UUID: SavedInterview] = [:]
        if manager.fileExists(atPath: workspaceURL.path) {
            do {
                let snapshot = try read(workspaceURL)
                contents.profiles = snapshot.profiles
                contents.draft = snapshot.draft
                contents.workspaceVerified = true
                if let embedded = snapshot.sessions, !embedded.isEmpty {
                    contents.needsMigration = true
                    for session in embedded { loaded[session.id] = session }
                }
            } catch {
                contents.workspaceUnreadable = true
            }
        }
        let files = readSessionFiles(in: sessionsDirectory)
        // A session file is newer than any copy embedded in a version 1 file.
        for session in files.sessions { loaded[session.id] = session }
        contents.sessions = loaded.values.sorted { $0.startedAt > $1.startedAt }
        contents.unreadableSessionFiles = files.unreadable
        return contents
    }

    nonisolated private static func writeProtected(_ data: Data, to url: URL) throws {
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    nonisolated private static func read(_ url: URL) throws -> Snapshot {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        if let size = attributes[.size] as? NSNumber, size.intValue > 32 * 1024 * 1024 {
            throw LocalInterviewStoreError.fileTooLarge
        }
        let result = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: url))
        guard result.version == 1 || result.version == 2 else { throw LocalInterviewStoreError.unreadableStore }
        return result
    }

    /// Loads every session file; unreadable ones are renamed so they are kept
    /// but never block the rest of the history.
    nonisolated private static func readSessionFiles(in directory: URL) -> (sessions: [SavedInterview], unreadable: Int) {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: directory.path) else { return ([], 0) }
        var sessions: [SavedInterview] = []
        var unreadable = 0
        let decoder = JSONDecoder()
        for name in names where name.hasSuffix(".json") {
            let url = directory.appendingPathComponent(name)
            do {
                let attributes = try manager.attributesOfItem(atPath: url.path)
                if let size = attributes[.size] as? NSNumber, size.intValue > maximumSessionBytes {
                    throw LocalInterviewStoreError.fileTooLarge
                }
                sessions.append(try decoder.decode(SavedInterview.self, from: Data(contentsOf: url)))
            } catch {
                unreadable += 1
                try? manager.moveItem(at: url, to: url.appendingPathExtension("unreadable"))
            }
        }
        return (sessions, unreadable)
    }
}
