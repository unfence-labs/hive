// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "HiveMobileStores",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(name: "HiveMobileStoresCore", targets: ["HiveMobileStoresCore"])
    ],
    targets: [
        .target(
            name: "HiveMobileStoresCore",
            path: "HiveMobile",
            exclude: [
                "Assets.xcassets",
                "HiveApp.swift",
                "Stores/ModelCatalog.swift",
                "Theme",
                "Views"
            ],
            sources: [
                "Models/AgentActivity.swift",
                "Models/BrainModels.swift",
                "Models/ConversationSurfaceModels.swift",
                "Models/ConversationTimeline.swift",
                "Models/Models.swift",
                "Models/TimelineSteps.swift",
                "Models/WebSocketTypes.swift",
                "Services/APIClient.swift",
                "Services/HiveHTTP.swift",
                "Services/KeychainTokenStore.swift",
                "Services/ServerConnection.swift",
                "Services/ServerEndpoint.swift",
                "Stores/AnsiLogParser.swift",
                "Stores/AutomationFormatting.swift",
                "Stores/BackgroundAgentDerivation.swift",
                "Stores/ChatDraftStore.swift",
                "Stores/ComposerAutocomplete.swift",
                "Stores/ConversationFind.swift",
                "Stores/ConversationHistoryDiskCache.swift",
                "Stores/ConversationStoreCache.swift",
                "Stores/ConversationStore.swift",
                "Stores/GoalDerivation.swift",
                "Stores/GoalFormatting.swift",
                "Stores/HubEventRouting.swift",
                "Stores/HubFramePipeline.swift",
                "Stores/HubStatusMonitor.swift",
                "Stores/HubOrganization.swift",
                "Stores/HubSubscriptionSync.swift",
                "Stores/MarkdownStructure.swift",
                "Stores/ProjectStore.swift",
                "Stores/ScriptStreamControl.swift",
                "Stores/SubAgentStatus.swift",
                "Stores/TaskDerivation.swift",
                "Stores/TokenFormatting.swift",
                "Stores/TranscriptFollow.swift",
                "Stores/TranscriptWindow.swift",
                "Stores/ToolDisplay.swift",
                "Stores/ToolInputParsing.swift",
                "Stores/WorkspaceDiff.swift",
                "Stores/WorkspaceSourcePicker.swift"
            ]
        ),
        .testTarget(
            name: "HiveMobileStoresCoreTests",
            dependencies: [
                "HiveMobileStoresCore"
            ],
            path: "Tests/ChatDraftStoreTests"
        )
    ]
)
