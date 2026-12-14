import Testing
@testable import HiveMobileStoresCore

@Suite("Conversation surface models")
struct ConversationSurfaceModelsTests {
    @Test("Restoring a tall composer moves the scroll limit beyond the old near-bottom threshold")
    func restoredComposer() {
        let initial = TranscriptViewport(contentHeight: 1400, containerHeight: 800, bottomInset: 0, offset: 600)
        let resized = TranscriptViewport(contentHeight: 1400, containerHeight: 640, bottomInset: 0, offset: 600)
        let settled = TranscriptViewport(contentHeight: 1400, containerHeight: 640, bottomInset: 0, offset: 760)

        #expect(initial.isNearBottom)
        #expect(!resized.isNearBottom)
        #expect(resized.needsBottomCorrection(after: initial))
        #expect(!settled.needsBottomCorrection(after: resized))
    }

    @Test("Keyboard insets and measured row heights can each change the bottom")
    func keyboardAndRowLayout() {
        let start = TranscriptViewport(contentHeight: 1000, containerHeight: 600, bottomInset: 0, offset: 400)
        let keyboard = TranscriptViewport(contentHeight: 1000, containerHeight: 600, bottomInset: 260, offset: 400)
        let measured = TranscriptViewport(contentHeight: 1060, containerHeight: 600, bottomInset: 260, offset: 660)

        #expect(keyboard.needsBottomCorrection(after: start))
        #expect(measured.needsBottomCorrection(after: keyboard))
        #expect(measured.isNearBottom)
    }

    @Test("Scrolling up alone never requests a correction and short content stays at the top")
    func manualScrollAndShortTranscript() {
        let bottom = TranscriptViewport(contentHeight: 1000, containerHeight: 600, bottomInset: 0, offset: 400)
        let reading = TranscriptViewport(contentHeight: 1000, containerHeight: 600, bottomInset: 0, offset: 120)
        let short = TranscriptViewport(contentHeight: 200, containerHeight: 600, bottomInset: 0, offset: 0)

        #expect(!reading.isNearBottom)
        #expect(!reading.needsBottomCorrection(after: bottom))
        #expect(!short.needsBottomCorrection(after: reading))
    }

    @Test("Brain workspace uses the shared workspace conversation surface")
    func brainWorkspaceUsesSharedWorkspaceSurface() {
        let state = BrainState(
            exists: true,
            repoUrl: "https://github.com/example/brain",
            createdAt: "2026-06-09T15:00:00.000Z",
            lastSyncedAt: "2026-06-09T15:05:00.000Z"
        )

        let workspace = makeBrainWorkspace(from: state)

        #expect(workspace.id == BRAIN_WORKSPACE_ID)
        #expect(isBrainWorkspaceId(workspace.id))
        #expect(workspace.name == "Brain")
        #expect(workspace.projectName == "Brain")
        #expect(workspace.branch == "main")
        #expect(workspace.status == .idle)
        #expect(workspace.createdAt == state.createdAt)
        #expect(workspace.activeSessionId == nil)
        #expect(workspace.defaultBranch == nil)
    }

    @Test("Brain workspace tolerates missing state while loading")
    func brainWorkspaceToleratesMissingState() {
        let workspace = makeBrainWorkspace(from: nil)

        #expect(workspace.id == BRAIN_WORKSPACE_ID)
        #expect(workspace.createdAt == "")
    }
}
