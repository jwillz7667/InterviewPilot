import SwiftUI

@main
struct InterviewPilotApp: App {
    /// `init` does no file work; saved data is read by `load()` below.
    @State private var store = LocalInterviewStore()
    @State private var activeSession: SessionLaunch?

    var body: some Scene {
        WindowGroup {
            // Shows a loading state until `store.isLoaded`.
            PersonalWorkspaceView(store: store) { configuration in
                activeSession = SessionLaunch(configuration: configuration)
            }
            .task { await store.load() }
            .fullScreenCover(item: $activeSession) { launch in
                LiveSessionView(configuration: launch.configuration, store: store)
            }
        }
    }
}

private struct SessionLaunch: Identifiable {
    let id = UUID()
    let configuration: InterviewConfiguration
}
