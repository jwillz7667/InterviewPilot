import XCTest
@testable import InterviewPilotCore

@MainActor
final class LocalInterviewStoreTests: XCTestCase {
    private struct SimulatedFailure: Error {}

    private func temporaryStoreURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("InterviewPilotStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("workspace.json")
    }

    /// Opens the store at `url` the way the app does: construct, then load.
    private func loadedStore(_ url: URL) async -> LocalInterviewStore {
        let store = LocalInterviewStore(fileURL: url)
        await store.load()
        return store
    }

    func testSessionCheckpointsUpsertWithoutDuplicateHistory() async throws {
        let url = try temporaryStoreURL()
        let store = LocalInterviewStore(fileURL: url)
        await store.load()
        var session = SavedInterview(configuration: InterviewConfiguration(), messages: [
            InterviewMessage(role: .user, content: "Tell me about your work.")
        ])
        try await store.saveSession(session)
        session.messages.append(InterviewMessage(role: .assistant, content: "I build scheduling tools."))
        try await store.saveSession(session)
        let reopened = await loadedStore(url)
        XCTAssertEqual(reopened.sessions.count, 1)
        XCTAssertEqual(reopened.sessions.first?.messages.count, 2)
        XCTAssertEqual(reopened.sessions.first?.id, session.id)
    }

    func testConcurrentProfileAndSessionWritesPreserveBothChanges() async throws {
        let url = try temporaryStoreURL()
        let store = LocalInterviewStore(fileURL: url)
        await store.load()
        let profile = CandidateProfile(name: "Taylor", resume: "Engineering experience")
        let session = SavedInterview(configuration: InterviewConfiguration())
        async let profileSave: Void = store.saveProfile(profile)
        async let sessionSave: Void = store.saveSession(session)
        _ = try await (profileSave, sessionSave)
        let reopened = await loadedStore(url)
        XCTAssertEqual(reopened.profiles.map(\.id), [profile.id])
        XCTAssertEqual(reopened.sessions.map(\.id), [session.id])
    }

    func testCorruptStoreBlocksWritesAndRestoresVerifiedBackup() async throws {
        let url = try temporaryStoreURL()
        let store = LocalInterviewStore(fileURL: url)
        await store.load()
        let first = CandidateProfile(name: "First")
        try await store.saveProfile(first)
        try await store.saveProfile(CandidateProfile(name: "Second"))
        let unreadable = Data("not valid JSON".utf8)
        try unreadable.write(to: url)
        let reopened = LocalInterviewStore(fileURL: url)
        await reopened.load()
        XCTAssertTrue(reopened.requiresRecovery)
        XCTAssertNotNil(reopened.errorMessage)
        do {
            try await reopened.saveDraft(InterviewConfiguration())
            XCTFail("Corrupt data must not be silently overwritten.")
        } catch { }
        XCTAssertEqual(try Data(contentsOf: url), unreadable)
        try await reopened.restoreBackup()
        XCTAssertFalse(reopened.requiresRecovery)
        XCTAssertNil(reopened.errorMessage)
        XCTAssertEqual(reopened.profiles.map(\.id), [first.id])
        let names = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        XCTAssertTrue(names.contains { $0.contains("unreadable-") })
        let recovered = await loadedStore(url)
        XCTAssertEqual(recovered.profiles.map(\.id), [first.id])
    }

    func testFailedWriteKeepsInMemoryEditsAndRetryPersistsThem() async throws {
        let url = try temporaryStoreURL()
        let blockedDirectory = url.deletingLastPathComponent().appendingPathComponent("blocked")
        try Data("not a directory".utf8).write(to: blockedDirectory)
        let destination = blockedDirectory.appendingPathComponent("workspace.json")
        let store = LocalInterviewStore(fileURL: destination)
        await store.load()
        let profile = CandidateProfile(name: "Kept in memory")
        do {
            try await store.saveProfile(profile)
            XCTFail("Writing below a regular file should fail.")
        } catch { }
        XCTAssertEqual(store.profiles.map(\.id), [profile.id])
        XCTAssertNotNil(store.errorMessage)
        try FileManager.default.removeItem(at: blockedDirectory)
        try await store.retrySave()
        XCTAssertNil(store.errorMessage)
        let reopened = await loadedStore(destination)
        XCTAssertEqual(reopened.profiles.map(\.id), [profile.id])
    }

    func testVersionOneWorkspaceMigratesSessionsToSeparateFiles() async throws {
        let url = try temporaryStoreURL()
        let profile = CandidateProfile(name: "Legacy")
        let old = SavedInterview(configuration: InterviewConfiguration(), messages: [InterviewMessage(role: .user, content: "Old question")])
        let legacy = LocalInterviewStore.Snapshot(version: 1, profiles: [profile], sessions: [old], draft: InterviewConfiguration())
        try JSONEncoder().encode(legacy).write(to: url)
        let store = LocalInterviewStore(fileURL: url)
        await store.load()
        XCTAssertEqual(store.sessions.map(\.id), [old.id])
        try await store.saveDraft(InterviewConfiguration())
        let sessionFile = url.deletingLastPathComponent().appendingPathComponent("sessions/\(old.id.uuidString).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sessionFile.path))
        let rewritten = try JSONDecoder().decode(LocalInterviewStore.Snapshot.self, from: Data(contentsOf: url))
        XCTAssertEqual(rewritten.version, 2)
        XCTAssertNil(rewritten.sessions)
        let reopened = await loadedStore(url)
        XCTAssertEqual(reopened.sessions.map(\.id), [old.id])
        XCTAssertEqual(reopened.profiles.map(\.id), [profile.id])
    }

    func testLiveCheckpointWritesOnlyItsOwnSessionFile() async throws {
        let url = try temporaryStoreURL()
        let store = LocalInterviewStore(fileURL: url)
        await store.load()
        try await store.saveProfile(CandidateProfile(name: "Taylor"))
        let workspaceBefore = try Data(contentsOf: url)
        var session = SavedInterview(configuration: InterviewConfiguration())
        for turn in 0..<30 {
            session.messages.append(InterviewMessage(role: .user, content: "Q\(turn)"))
            try await store.saveSession(session)
        }
        XCTAssertEqual(try Data(contentsOf: url), workspaceBefore, "a checkpoint must not rewrite the workspace file")
        let reopened = await loadedStore(url)
        XCTAssertEqual(reopened.sessions.first?.messages.count, 30)
    }

    func testUnreadableSessionFileIsSetAsideWithoutBlockingHistory() async throws {
        let url = try temporaryStoreURL()
        let store = LocalInterviewStore(fileURL: url)
        await store.load()
        let good = SavedInterview(configuration: InterviewConfiguration())
        try await store.saveSession(good)
        let sessions = url.deletingLastPathComponent().appendingPathComponent("sessions")
        try Data("broken".utf8).write(to: sessions.appendingPathComponent("\(UUID().uuidString).json"))
        let reopened = LocalInterviewStore(fileURL: url)
        await reopened.load()
        XCTAssertEqual(reopened.sessions.map(\.id), [good.id])
        XCTAssertNotNil(reopened.storageNotice)
        XCTAssertFalse(reopened.requiresRecovery)
        let names = try FileManager.default.contentsOfDirectory(atPath: sessions.path)
        XCTAssertTrue(names.contains { $0.hasSuffix(".unreadable") })
    }

    func testDeletingASessionRemovesItsFile() async throws {
        let url = try temporaryStoreURL()
        let store = LocalInterviewStore(fileURL: url)
        await store.load()
        let session = SavedInterview(configuration: InterviewConfiguration())
        try await store.saveSession(session)
        try await store.deleteSession(session.id)
        let reopened = await loadedStore(url)
        XCTAssertTrue(reopened.sessions.isEmpty)
    }

    func testSessionsCanAlwaysBeSavedPastTheRecommendedCount() async throws {
        let url = try temporaryStoreURL()
        let store = LocalInterviewStore(fileURL: url)
        await store.load()
        for index in 0...LocalInterviewStore.recommendedMaximumSessions {
            try await store.saveSession(SavedInterview(startedAt: Date(timeIntervalSince1970: Double(index)), configuration: InterviewConfiguration()))
        }
        XCTAssertEqual(store.sessions.count, LocalInterviewStore.recommendedMaximumSessions + 1)
        XCTAssertNotNil(store.storageNotice)
    }

    // MARK: Loading

    func testInitDoesNoFileWorkUntilLoad() async throws {
        let url = try temporaryStoreURL()
        let seed = await loadedStore(url)
        let profile = CandidateProfile(name: "Taylor")
        try await seed.saveProfile(profile)
        let sessions = url.deletingLastPathComponent().appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let broken = sessions.appendingPathComponent("\(UUID().uuidString).json")
        try Data("broken".utf8).write(to: broken)

        let store = LocalInterviewStore(fileURL: url)
        XCTAssertFalse(store.isLoaded)
        XCTAssertTrue(store.profiles.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: broken.path), "init must not read or rename files")

        await store.load()
        XCTAssertTrue(store.isLoaded)
        XCTAssertEqual(store.profiles.map(\.id), [profile.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: broken.path))
        XCTAssertNotNil(store.storageNotice)
        await store.load()
        XCTAssertEqual(store.profiles.map(\.id), [profile.id], "a second load reuses the first")
    }

    func testWriteBeforeLoadWaitsForSavedData() async throws {
        let url = try temporaryStoreURL()
        let legacyProfile = CandidateProfile(name: "Saved earlier")
        let old = SavedInterview(configuration: InterviewConfiguration(), messages: [InterviewMessage(role: .user, content: "Old question")])
        let legacy = LocalInterviewStore.Snapshot(version: 1, profiles: [legacyProfile], sessions: [old], draft: InterviewConfiguration())
        try JSONEncoder().encode(legacy).write(to: url)

        let store = LocalInterviewStore(fileURL: url)
        let added = CandidateProfile(name: "Added before load")
        try await store.saveProfile(added)
        XCTAssertTrue(store.isLoaded)
        XCTAssertEqual(store.profiles.map(\.id), [legacyProfile.id, added.id])
        XCTAssertEqual(store.sessions.map(\.id), [old.id])

        let reopened = await loadedStore(url)
        XCTAssertEqual(reopened.profiles.map(\.id), [legacyProfile.id, added.id])
        XCTAssertEqual(reopened.sessions.map(\.id), [old.id])
        let sessionFile = url.deletingLastPathComponent().appendingPathComponent("sessions/\(old.id.uuidString).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sessionFile.path))
    }

    func testDraftSavedWhileLoadingDoesNotDropProfiles() async throws {
        let url = try temporaryStoreURL()
        let seed = await loadedStore(url)
        let profile = CandidateProfile(name: "Taylor")
        try await seed.saveProfile(profile)

        let store = LocalInterviewStore(fileURL: url)
        var draft = InterviewConfiguration()
        draft.role = "Engineer"
        async let loading: Void = store.load()
        async let saving: Void = store.saveDraft(draft)
        _ = try await (loading, saving)
        let reopened = await loadedStore(url)
        XCTAssertEqual(reopened.profiles.map(\.id), [profile.id])
        XCTAssertEqual(reopened.draft.role, "Engineer")
    }

    // MARK: Unsaved state

    func testFailedSessionWriteIsRetriedAndSurvivesReopen() async throws {
        let url = try temporaryStoreURL()
        let sessionsPath = url.deletingLastPathComponent().appendingPathComponent("sessions")
        try Data("not a directory".utf8).write(to: sessionsPath)
        let store = LocalInterviewStore(fileURL: url)
        await store.load()
        let session = SavedInterview(configuration: InterviewConfiguration(), messages: [InterviewMessage(role: .user, content: "Keep me")])
        do {
            try await store.saveSession(session)
            XCTFail("Writing below a regular file should fail.")
        } catch { }
        XCTAssertNotNil(store.errorMessage)
        XCTAssertEqual(store.sessions.map(\.id), [session.id])

        try FileManager.default.removeItem(at: sessionsPath)
        try await store.retrySave()
        XCTAssertNil(store.errorMessage)
        let reopened = await loadedStore(url)
        XCTAssertEqual(reopened.sessions.map(\.id), [session.id])
        XCTAssertEqual(reopened.sessions.first?.messages.first?.content, "Keep me")
    }

    func testFailedDeleteIsRetried() async throws {
        let url = try temporaryStoreURL()
        let store = LocalInterviewStore(fileURL: url)
        await store.load()
        let session = SavedInterview(configuration: InterviewConfiguration())
        try await store.saveSession(session)
        let sessionFile = url.deletingLastPathComponent().appendingPathComponent("sessions/\(session.id.uuidString).json")

        store.removeFile = { _ in throw SimulatedFailure() }
        do {
            try await store.deleteSession(session.id)
            XCTFail("The simulated delete should fail.")
        } catch { }
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertNotNil(store.errorMessage)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sessionFile.path))

        store.removeFile = { try FileManager.default.removeItem(at: $0) }
        try await store.retrySave()
        XCTAssertNil(store.errorMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile.path))
        let reopened = await loadedStore(url)
        XCTAssertTrue(reopened.sessions.isEmpty)
    }

    func testWarningStaysUntilTheFailedItemIsSaved() async throws {
        let url = try temporaryStoreURL()
        let sessionsPath = url.deletingLastPathComponent().appendingPathComponent("sessions")
        try Data("not a directory".utf8).write(to: sessionsPath)
        let store = LocalInterviewStore(fileURL: url)
        await store.load()
        let session = SavedInterview(configuration: InterviewConfiguration())
        do { try await store.saveSession(session) } catch { }
        XCTAssertNotNil(store.errorMessage)

        // Unrelated writes succeed but must not hide the unsaved session.
        try await store.saveDraft(InterviewConfiguration())
        try await store.saveProfile(CandidateProfile(name: "Taylor"))
        XCTAssertNotNil(store.errorMessage)

        // A later successful checkpoint of the same session clears it.
        try FileManager.default.removeItem(at: sessionsPath)
        try await store.saveSession(session)
        XCTAssertNil(store.errorMessage)
    }

    func testDeletingAnUnsavedSessionClearsItsWarning() async throws {
        let url = try temporaryStoreURL()
        let sessionsPath = url.deletingLastPathComponent().appendingPathComponent("sessions")
        try Data("not a directory".utf8).write(to: sessionsPath)
        let store = LocalInterviewStore(fileURL: url)
        await store.load()
        let session = SavedInterview(configuration: InterviewConfiguration())
        do { try await store.saveSession(session) } catch { }
        XCTAssertNotNil(store.errorMessage)
        try await store.deleteSession(session.id)
        XCTAssertNil(store.errorMessage)
    }
}
