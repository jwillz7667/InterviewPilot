// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "InterviewPilotCore",
    // Isolated deinit (SE-0371) needs the macOS 15.4 / iOS 18.4 runtime.
    platforms: [.macOS("15.4"), .iOS("18.4")],
    products: [.library(name: "InterviewPilotCore", targets: ["InterviewPilotCore"])],
    targets: [
        .target(name: "InterviewPilotCore", path: "InterviewPilot",
                exclude: ["Assets.xcassets", "Resources", "Features", "Services/Audio",
                          "Services/Document", "Services/Storage/DeepgramKeyStore.swift",
                          "InterviewPilotApp.swift", "Info.plist", "InterviewPilot.entitlements", "PrivacyInfo.xcprivacy"],
                sources: ["Core", "Services/AI", "Services/Storage/LocalInterviewStore.swift"]),
        .testTarget(name: "InterviewPilotCoreTests", dependencies: ["InterviewPilotCore"],
                    path: "Tests/InterviewPilotCoreTests")
    ]
)
