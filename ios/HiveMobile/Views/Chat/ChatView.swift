import Combine
import SwiftUI

private struct ChatReadProgress: Hashable {
    let isReady: Bool
    let assistantMessageCount: Int
}

struct ChatView: View {
    let workspace: Workspace
    let session: SessionMetadata
    let store: ConversationStore

    @State private var timelineExpansion = ConversationTimelineExpansion()
    @State private var draft = ""
    @State private var isLoading = true
    @State private var showSkeleton = false
    /// Saved messages are on screen while the latest ones are fetched.
    @State private var isSyncing = false
    @State private var showSyncing = false
    @State private var planModeEnabled = false
    @State private var thinkingLevel: ThinkingLevel = .high
    @State private var fastModeEnabled = false
    @State private var outputStyle: OutputStyle = .default
    @State private var selectedModelId: String = ""
    @State private var draftAttachments: [ImageAttachment] = []
    @State private var transcriptWindow = TranscriptWindow()
    @State private var pendingWindowScroll: TranscriptWindowScroll?
    @State private var transcriptFollow = TranscriptFollow()
    @State private var isTranscriptScrolling = false
    @State private var isTouchingTranscript = false
    @State private var showQuestionSheet = false
    @State private var findOpen = false
    @State private var findQuery = ""
    @State private var findModel = ConversationFindModel()
    @State private var transcriptScroller = TranscriptScroller()
    @FocusState private var findFieldFocused: Bool

    // Composer autocomplete (#file, /command, @agent)
    @State private var activeAutocomplete: ComposerAutocomplete.Active?
    @State private var draftFileMentions: [FileMention] = []
    @State private var completionFiles: [String]?
    @State private var preparedFileCandidates: [ComposerAutocomplete.FileCandidate]?
    @State private var completionItems: [CompletionItem]?
    @State private var completionItemsProvider: String?

    @Environment(ModelCatalog.self) private var modelCatalog
    @Environment(ProjectStore.self) private var projectStore

    private let api = APIClient()
    private let draftStore = ChatDraftStore.shared

    private var lockedProvider: String? {
        if let provider = store.lockedProvider ?? session.lockedProvider {
            return provider
        }
        // Backfill: pre-multi-model sessions have no lockedProvider but were always Claude.
        if session.assistantMessageCount > 0 {
            return "claude"
        }
        return nil
    }

    private var selectedModel: ModelCatalogEntry? {
        modelCatalog.models.first { $0.id == selectedModelId }
    }

    /// Resolve the model to open this conversation on. Prefer the session's
    /// locked provider's default model so an existing chat (e.g. Opus) doesn't
    /// open on the global default, which may be a different provider (e.g. Codex)
    /// after the in-memory draft is gone (app relaunch). Mirrors the web's
    /// `useModels(lockedProvider)` seeding.
    private func initialModelId() -> String {
        if let lastModelId = session.lastRunOptions?.model,
           let match = modelCatalog.models.first(where: {
               $0.id == lastModelId && (lockedProvider == nil || $0.provider == lockedProvider)
           }) {
            return match.id
        }
        if let provider = lockedProvider {
            if let match = modelCatalog.models.first(where: { $0.provider == provider && $0.isDefault == true })
                ?? modelCatalog.models.first(where: { $0.provider == provider }) {
                return match.id
            }
        }
        return modelCatalog.defaultModelId
    }

    private func applySessionRunOptions() {
        selectedModelId = initialModelId()
        planModeEnabled = session.lastRunOptions?.planMode ?? false
        thinkingLevel = session.lastRunOptions?.thinkingLevel ?? .high
        fastModeEnabled = session.lastRunOptions?.fastMode ?? false
        outputStyle = session.lastRunOptions?.outputStyle ?? .default
    }

    private var selectedCapabilities: ProviderCapabilities? {
        selectedModel?.capabilities
    }

    private var effectiveOutputStyle: OutputStyle? {
        outputStyle.resolved(in: selectedCapabilities?.outputStyles ?? [])
    }

    private var isOutputStyleLocked: Bool {
        session.assistantMessageCount > 0 || store.hasUserMessage
    }

    private var contextUsage: ContextUsageData {
        ContextUsageData.derive(from: store.messages, contextWindow: selectedModel?.contextWindow)
    }

    private var navigationTitle: String {
        workspace.projectName ?? workspace.name
    }

    private var navigationSubtitle: String {
        if showSyncing { return "Updating…" }
        return "\(workspace.name) · \(store.branchInfo?.name ?? workspace.branch)"
    }

    /// Saved messages are shown but the latest couldn't be fetched while the
    /// server is reachable. When offline, the app-wide connection banner
    /// already says so and the fetch retries on reconnect.
    private var showsSyncFailure: Bool {
        !isSyncing
            && !store.messages.isEmpty
            && store.historyLoadFailed(for: session.sessionId)
            && projectStore.statusMonitor.connectionState == .connected
    }

    private var pendingToolUseIds: Set<String> {
        Set(store.pendingToolInputs.map(\.toolUseId))
    }

    private var readProgress: ChatReadProgress {
        ChatReadProgress(
            isReady: !isLoading,
            assistantMessageCount: store.messages.lazy.filter {
                $0.role == .assistant && (!$0.content.isEmpty || $0.cancelled == true)
            }.count
        )
    }

    private var chatScreen: some View {
        VStack(spacing: 0) {
            if isLoading {
                if showSkeleton {
                    ConversationLoadingSkeleton()
                } else {
                    Spacer()
                }
            } else if store.messages.isEmpty && !store.isStreaming && store.streamingBubbleMessage == nil {
                Spacer()
                if store.historyLoadFailed(for: session.sessionId) {
                    VStack(spacing: 12) {
                        Text("Couldn't load this conversation")
                            .font(WhisperFont.scaled(14))
                            .foregroundStyle(WhisperColor.textSecondary)
                        Button {
                            Task { await loadMessages() }
                        } label: {
                            Label("Retry", systemImage: "arrow.clockwise")
                                .font(WhisperFont.scaled(13).weight(.semibold))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(WhisperColor.danger)
                    }
                } else if isBrainWorkspaceId(workspace.id) {
                    BrainSessionEmptyState()
                } else {
                    SessionEmptyState(
                        projectName: workspace.projectName ?? workspace.name,
                        workspaceName: workspace.name,
                        branch: store.branchInfo?.name ?? workspace.branch,
                        defaultBranch: workspace.defaultBranch ?? "main"
                    )
                }
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    transcriptList
                        .listStyle(.plain)
                        .environment(\.defaultMinListRowHeight, 0)
                        .scrollContentBackground(.hidden)
                        .defaultScrollAnchor(.bottom, for: .initialOffset)
                        .defaultScrollAnchor(.topLeading, for: .alignment)
                        .scrollDismissesKeyboard(.interactively)
                        .onAppear {
                            scrollToBottomIfNeeded(proxy)
                        }
                        // Settles the follow on the laid-out geometry: rows land
                        // with estimated heights and reach their real ones over the
                        // next layout passes, and the composer or keyboard resizes
                        // the viewport. Each resize re-runs this until the bottom holds.
                        .onScrollGeometryChange(for: TranscriptGeometry.self) { geometry in
                            TranscriptGeometry(
                                contentHeight: geometry.contentSize.height,
                                viewportHeight: geometry.visibleRect.height,
                                isNearBottom: geometry.contentSize.height - geometry.visibleRect.maxY
                                    < Self.scrollBottomTolerance
                            )
                        } action: { previous, geometry in
                            // Find navigation scrolls outside the scroll view's phases.
                            let shouldFollow = transcriptFollow.geometryChanged(
                                isNearBottom: geometry.isNearBottom,
                                sizeChanged: geometry.contentHeight != previous.contentHeight
                                    || geometry.viewportHeight != previous.viewportHeight,
                                isScrolling: isTranscriptScrolling || findOpen
                            )
                            if shouldFollow { scrollToBottomIfNeeded(proxy) }
                        }
                        .onScrollPhaseChange { _, phase in
                            // A finger that has not moved yet (tracking) is not a scroll.
                            isTranscriptScrolling = phase != .idle && phase != .tracking
                        }
                        .onChange(of: timelineExpansion.toggleCount) {
                            transcriptFollow.detach()
                        }
                        .background(
                            // A finger on the transcript pauses auto-scroll AND the
                            // streaming delta flush: any transcript movement (our
                            // scrollTo or the List's own bottom-anchoring on content
                            // growth) cancels the long-press copy interaction while
                            // streaming. SwiftUI gestures on a List never fire for
                            // stationary touches, so this observes at the UIKit level.
                            TranscriptTouchProbe { touching in
                                isTouchingTranscript = touching
                                store.setStreamingUIHold(touching)
                                if touching {
                                    transcriptScroller.cancelScroll()
                                    // The user is reading: keep these rows rendered whatever arrives.
                                    transcriptWindow.pin(in: store.messages)
                                }
                            } onCollectionView: { collectionView in
                                transcriptScroller.collectionView = collectionView
                            }
                        )
                        .background(
                            TranscriptBottomFollower(store: store) {
                                scrollToBottomIfNeeded(proxy)
                            }
                        )
                        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                            scrollToBottomIfNeeded(proxy)
                        }
                        .onChange(of: transcriptWindow) {
                            // Runs once the List has the rows the window just grew by.
                            guard let scroll = pendingWindowScroll else { return }
                            pendingWindowScroll = nil
                            switch scroll {
                            case .keepOnTop(let messageId):
                                proxy.scrollTo(messageId, anchor: .top)
                            case .bottom:
                                scrollToBottom(proxy, force: true)
                            case .findMatch(let match):
                                scrollToRenderedFindMatch(match, proxy: proxy)
                            }
                        }
                        .onChange(of: findModel.activeMatch) { _, match in
                            guard findOpen, let match else { return }
                            scrollToFindMatch(match, proxy: proxy)
                        }
                }
            }

        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .hiveScreenBackground()
        .safeAreaInset(edge: .top, spacing: 0) {
            if findOpen {
                ConversationFindBar(
                    query: $findQuery,
                    focused: $findFieldFocused,
                    onSubmit: { findModel.update(messages: findableMessages, query: findQuery) },
                    onClose: closeFind
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // The composer keeps its place while find is open. Removing it
            // resizes the transcript's viewport, and a List at its bottom
            // follows a resizing viewport in steps, not smoothly.
            composerStack
                .opacity(findOpen ? 0 : 1)
                .allowsHitTesting(!findOpen)
                .overlay(alignment: .bottomTrailing) {
                    if findOpen {
                        ConversationFindNavigator(
                            enabled: findModel.matchCount > 0,
                            onPrevious: { findModel.previous() },
                            onNext: { findModel.next() }
                        )
                        .padding(.trailing, HiveSpacing.lg)
                        .padding(.bottom, HiveSpacing.lg)
                        .transition(.scale(scale: 0.85, anchor: .bottomTrailing).combined(with: .opacity))
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if findOpen, !findQuery.isEmpty {
                        ConversationFindCounter(
                            matchCount: findModel.matchCount,
                            displayIndex: findModel.displayIndex,
                            noResults: findModel.query == findQuery && findModel.matchCount == 0
                        )
                        .padding(.leading, HiveSpacing.lg)
                        .padding(.bottom, HiveSpacing.lg)
                        .transition(.scale(scale: 0.85, anchor: .bottomLeading).combined(with: .opacity))
                    }
                }
        }
        .navigationTitle(navigationTitle)
        .navigationSubtitle(Text(navigationSubtitle))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: openFind) {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel("Search in conversation")
                .disabled(isLoading || store.messages.isEmpty)
            }
        }
        .toolbar(findOpen ? .hidden : .automatic, for: .navigationBar)
        .sensoryFeedback(.success, trigger: store.visibleCompletionCount)
        .sheet(isPresented: $showQuestionSheet) {
            ToolInputSheet(pendingInputs: store.pendingToolInputs) { pending, result in
                respondToTool(pending: pending, result: result)
            }
        }
        .onChange(of: store.pendingToolInputs.map(\.requestId)) { oldIds, newIds in
            // A newly-arrived question auto-presents the sheet; answering or the
            // turn ending clears the questions and closes it. Dismissing only
            // hides the sheet — the questions persist and surface as a chip.
            if !Set(newIds).subtracting(oldIds).isEmpty {
                showQuestionSheet = true
            } else if newIds.isEmpty {
                showQuestionSheet = false
            }
        }
    }

    var body: some View {
        chatScreen
            .task { await setup() }
            .task { await modelCatalog.loadIfNeeded() }
            .task(id: readProgress) {
                guard readProgress.isReady else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                projectStore.statusMonitor.updateRenderedAssistantCount(
                    workspaceId: workspace.id,
                    sessionId: session.sessionId,
                    count: readProgress.assistantMessageCount
                )
            }
            .task(id: findQuery) {
                guard findOpen else { return }
                try? await Task.sleep(for: .milliseconds(200))
                if !Task.isCancelled {
                    findModel.update(messages: findableMessages, query: findQuery)
                }
            }
            .onChange(of: store.messages) {
                if findOpen, !findModel.query.isEmpty {
                    findModel.update(messages: findableMessages, query: findModel.query)
                }
            }
            .onChange(of: store.hasUserMessage) { _, hasUserMessage in
                if hasUserMessage, let seed = session.draftPrompt, draft == seed {
                    draft = ""
                }
            }
            .task(id: isLoading) { await raiseAfterGraceDelay(isLoading, $showSkeleton) }
            .task(id: isSyncing) { await raiseAfterGraceDelay(isSyncing, $showSyncing) }
            .onChange(of: projectStore.statusMonitor.connectionState) { _, state in
                // Only the chat on screen retries.
                guard state == .connected,
                      projectStore.statusMonitor.viewingSessionId == session.sessionId,
                      store.historyLoadFailed(for: session.sessionId) else { return }
                Task { await loadMessages() }
            }
            .onChange(of: modelCatalog.isLoaded) {
                if selectedModelId.isEmpty, !modelCatalog.defaultModelId.isEmpty {
                    selectedModelId = initialModelId()
                }
            }
            .onChange(of: selectedModelId) {
                guard !isOutputStyleLocked else { return }
                outputStyle = effectiveOutputStyle ?? .default
            }
            .onChange(of: store.agentPlanMode) { _, active in
                if let active {
                    planModeEnabled = active
                }
            }
            .onChange(of: draft) {
                handleDraftChange()
            }
            .onChange(of: store.diffStats) {
                guard completionFiles != nil else { return }
                completionFiles = nil
                preparedFileCandidates = nil
                if activeAutocomplete?.trigger == .file {
                    loadFileCompletionsIfNeeded()
                }
            }
            .onChange(of: lockedProvider) { _, newProvider in
                guard let newProvider, !selectedModelId.isEmpty else { return }
                let currentProvider = selectedModelId.split(separator: ":").first.map(String.init) ?? ""
                if currentProvider != newProvider {
                    let fallback = modelCatalog.models.first { $0.provider == newProvider && $0.isDefault == true }
                        ?? modelCatalog.models.first { $0.provider == newProvider }
                    if let fallback { selectedModelId = fallback.id }
                }
            }
            .onDisappear {
                store.isChatVisible = false
                saveCurrentDraft()
                store.onTurnCompleted = nil
                projectStore.statusMonitor.clearViewingSession(workspaceId: workspace.id, sessionId: session.sessionId)
            }
    }

    private func showsMessage(_ message: ChatMessage) -> Bool {
        message.role != .user || message.content != "Question dismissed."
    }

    /// The rendered page(s) of the transcript, filtered before the `ForEach`:
    /// a List whose `ForEach` yields a variable number of rows per element
    /// has to build every row to count them.
    private var renderedMessages: [ChatMessage] {
        transcriptWindow.rendered(store.messages).filter(showsMessage)
    }

    private var hasEarlierMessages: Bool {
        transcriptWindow.startIndex(in: store.messages) > 0
    }

    /// Finalized messages, then the in-progress turn until its finalized copy
    /// is in the transcript.
    private func transcriptRows(liveTurnId: String?) -> [TranscriptRow] {
        var rows = renderedMessages.map { TranscriptRow(id: $0.id, message: $0) }
        if let liveTurnId, !rows.contains(where: { $0.id == liveTurnId }) {
            rows.append(TranscriptRow(id: liveTurnId, message: nil))
        }
        return rows
    }

    private var transcriptList: some View {
        let liveTurnId = store.liveTurnId
        return List {
            if hasEarlierMessages {
                EarlierMessagesRow(onLoad: loadEarlierMessages)
                    .onAppear {
                        // Find navigation scrolls on its own; don't pull it away.
                        if !findOpen { loadEarlierMessages() }
                    }
                    .chatTranscriptRow()
            }

            ForEach(transcriptRows(liveTurnId: liveTurnId)) { row in
                TranscriptMessageRow(
                    row: row,
                    isLive: row.id == liveTurnId,
                    store: store,
                    pendingToolUseIds: pendingToolUseIds,
                    findHighlight: findOpen ? findModel.highlight(for: row.id) : nil,
                    timelineExpansion: timelineExpansion
                )
                .id(row.id)
                .chatTranscriptRow()
            }

            Color.clear
                .frame(height: 1)
                .id(bottomAnchorID)
                .chatTranscriptAnchorRow()
        }
    }

    // MARK: - Find in Conversation

    private var findableMessages: [FindableMessage] {
        store.messages.compactMap { message in
            guard showsMessage(message) else { return nil }
            if message.role == .assistant, message.timeline != nil {
                return FindableMessage(id: message.id, content: message.timelineSearchableText, rendersMarkdown: false)
            }
            return FindableMessage(id: message.id, content: message.content,
                                   rendersMarkdown: message.role == .assistant)
        }
    }

    private func openFind() {
        withAnimation(.snappy(duration: 0.25)) { findOpen = true }
        Task {
            try? await Task.sleep(for: .milliseconds(50))
            findFieldFocused = true
        }
    }

    private func closeFind() {
        findFieldFocused = false
        findQuery = ""
        findModel.reset()
        withAnimation(.snappy(duration: 0.25)) { findOpen = false }
    }

    /// Anchor the match's message proportionally to where the match sits in it,
    /// so a hit deep inside a long message still lands on screen. Prefers the
    /// UIKit scroller (smooth, distance-scaled animation on the List's backing
    /// collection view); SwiftUI's animated `scrollTo` stutters on rows whose
    /// heights are still estimated.
    private func scrollToFindMatch(_ match: ConversationFindMatch, proxy: ScrollViewProxy) {
        guard let index = store.messages.firstIndex(where: { $0.id == match.messageId }) else { return }
        // The match must stay rendered while new messages arrive, so reveal
        // pins the window even when it already renders the match.
        let isRendered = index >= transcriptWindow.startIndex(in: store.messages)
        transcriptWindow.reveal(index: index, in: store.messages)
        if isRendered {
            scrollToRenderedFindMatch(match, proxy: proxy)
        } else {
            // Scroll once the List has the row.
            pendingWindowScroll = .findMatch(match)
        }
    }

    private func scrollToRenderedFindMatch(_ match: ConversationFindMatch, proxy: ScrollViewProxy) {
        let displayed = renderedMessages
        guard let index = displayed.firstIndex(where: { $0.id == match.messageId }) else { return }
        let leadingRows = hasEarlierMessages ? 1 : 0
        let row = leadingRows + index

        let length = max(1, findModel.searchableLength(of: match.messageId) ?? 1)
        let ratio = min(0.85, max(0.15, Double(match.range.lowerBound) / Double(length)))

        let expectedRows = leadingRows + transcriptRows(liveTurnId: store.liveTurnId).count + 1

        if transcriptScroller.scrollToItem(row, expectedItemCount: expectedRows, anchorRatio: ratio) {
            return
        }
        withAnimation(.easeInOut(duration: 0.25)) {
            proxy.scrollTo(match.messageId, anchor: UnitPoint(x: 0.5, y: ratio))
        }
    }

    // MARK: - Composer

    private var composerStack: some View {
        VStack(spacing: HiveSpacing.sm) {
            let tasksState = store.tasksState
            let goal = store.goalState
            let agents = store.backgroundAgents
            if goal != nil || !tasksState.tasks.isEmpty || !agents.agents.isEmpty {
                TaskTrackerView(
                    goal: goal,
                    tasks: tasksState.tasks,
                    currentTask: tasksState.currentTask,
                    counts: tasksState.counts,
                    trackerStatus: tasksState.trackerStatus,
                    backgroundAgents: agents.agents,
                    backgroundRunningCount: agents.runningCount,
                    isStreaming: store.isStreaming
                )
            }
            if !store.pendingToolInputs.isEmpty, !showQuestionSheet {
                PendingQuestionChip(count: store.pendingToolInputs.count) {
                    showQuestionSheet = true
                }
            }
            if let failed = store.failedSend {
                FailedSendRow(
                    failed: failed,
                    onRetry: { Task { await store.retryFailedSend(for: failed.sessionId) } },
                    onDiscard: { store.discardFailedSend(for: failed.sessionId) }
                )
            }
            if showsSyncFailure {
                HistorySyncFailedRow { Task { await loadMessages() } }
                    .padding(.horizontal, 12)
            }
            if !suggestions.isEmpty {
                ComposerSuggestionPanel(suggestions: suggestions, onSelect: acceptSuggestion)
                    .padding(.horizontal, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            ChatInputBar(
                draft: $draft,
                draftAttachments: draftAttachments,
                isBusy: store.isBusy,
                planModeEnabled: $planModeEnabled,
                thinkingLevel: $thinkingLevel,
                fastModeEnabled: $fastModeEnabled,
                outputStyle: $outputStyle,
                isOutputStyleLocked: isOutputStyleLocked,
                models: modelCatalog.models,
                groupedModels: modelCatalog.groupedByProvider,
                selectedModelId: selectedModelId,
                defaultModelId: modelCatalog.defaultModelId,
                lockedProvider: lockedProvider,
                capabilities: selectedCapabilities,
                onModelSelect: { selectedModelId = $0 },
                contextUsage: contextUsage,
                onDraftAttachmentsChange: { draftAttachments = $0 },
                onSend: sendMessage,
                onStop: { Task { _ = await store.send?(.stop(sessionId: session.sessionId)) } }
            )
            .padding(.horizontal, 12)
        }
        .padding(.top, HiveSpacing.sm)
        .padding(.bottom, HiveSpacing.sm)
    }

    // MARK: - Setup

    private func setup() async {
        store.isChatVisible = true
        projectStore.statusMonitor.setViewingWorkspace(workspace.id, sessionId: session.sessionId)
        let selectedSessionId = session.sessionId

        // Wire post-turn re-sync: after done/cancelled, re-fetch messages from REST
        // so client-generated UUIDs are replaced with backend-assigned IDs.
        store.onTurnCompleted = { [weak store, api, workspace] sessionId in
            Task { @MainActor [weak store] in
                guard let store, store.sessionId == sessionId else { return }
                await store.loadHistoryIfNeeded(for: sessionId) { since in
                    try await api.fetchMessages(workspaceId: workspace.id, sessionId: sessionId, since: since)
                }
            }
        }

        // The switch only pulls live stream state over the WebSocket; history
        // comes from REST. Never make history wait on it: right after the app
        // returns to the foreground the socket is often still reconnecting.
        if store.sessionId == selectedSessionId {
            store.setFocusedSessionId(selectedSessionId)
            if projectStore.statusMonitor.isStreaming(workspaceId: workspace.id, sessionId: selectedSessionId) {
                Task { _ = await store.send?(.switchSession(sessionId: selectedSessionId)) }
            }
        } else {
            store.prepareSessionSwitch(selectedSessionId)
            Task { _ = await store.send?(.switchSession(sessionId: selectedSessionId)) }
        }
        restoreDraft(for: selectedSessionId)

        if selectedModelId.isEmpty {
            selectedModelId = initialModelId()
        }

        await loadMessages()
    }

    /// Raises `indicator` only once `active` has stayed true for 300 ms, so a
    /// quick load never flashes it; lowers it immediately.
    private func raiseAfterGraceDelay(_ active: Bool, _ indicator: Binding<Bool>) async {
        guard active else {
            indicator.wrappedValue = false
            return
        }
        try? await Task.sleep(for: .milliseconds(300))
        if !Task.isCancelled {
            indicator.wrappedValue = true
        }
    }

    private func loadMessages() async {
        let sessionId = session.sessionId
        // Instant open: show the saved history (memory, else disk) right away;
        // the fetch below then only pulls what changed since.
        let showsSavedHistory = await store.restoreCachedHistory(for: sessionId)
        if showsSavedHistory { isLoading = false }
        isSyncing = showsSavedHistory
        await store.loadHistoryIfNeeded(for: sessionId) { since in
            try await api.fetchMessages(workspaceId: workspace.id, sessionId: sessionId, since: since)
        }
        isSyncing = false
        isLoading = false
    }

    // MARK: - Composer Autocomplete

    private var supportsCompletions: Bool {
        selectedCapabilities?.completions ?? true
    }

    /// Provider whose `/` commands apply: the locked provider when the session
    /// is pinned, else the selected model's provider. Mirrors the web.
    private var completionProvider: String? {
        lockedProvider ?? (selectedModelId.isEmpty ? nil : selectedModelId.split(separator: ":").first.map(String.init))
    }

    private var suggestions: [ComposerSuggestion] {
        guard let active = activeAutocomplete else { return [] }
        switch active.trigger {
        case .file:
            guard let candidates = preparedFileCandidates else { return [] }
            return ComposerAutocomplete.matchFiles(candidates, query: active.query).map { .file($0) }
        case .command, .agent:
            guard let items = completionItems else { return [] }
            let type = active.trigger == .command ? "slash_command" : "agent"
            return ComposerAutocomplete.filterItems(items, type: type, query: active.query).map { .item($0) }
        }
    }

    private func handleDraftChange() {
        draftFileMentions = ComposerAutocomplete.pruneMentions(draftFileMentions, text: draft)

        let active = ComposerAutocomplete.detect(in: draft, supportsCompletions: supportsCompletions)
        withAnimation(.snappy(duration: 0.22)) {
            activeAutocomplete = active
        }
        guard let active else { return }

        switch active.trigger {
        case .file:
            loadFileCompletionsIfNeeded()
        case .command, .agent:
            loadCompletionItemsIfNeeded()
        }
    }

    private func loadFileCompletionsIfNeeded() {
        guard completionFiles == nil else { return }
        completionFiles = []
        preparedFileCandidates = []
        Task {
            guard let files = try? await api.fetchFileCompletions(workspaceId: workspace.id) else {
                completionFiles = nil
                preparedFileCandidates = nil
                return
            }
            let prepared = ComposerAutocomplete.prepareFiles(files)
            withAnimation(.snappy(duration: 0.22)) {
                completionFiles = files
                preparedFileCandidates = prepared
            }
        }
    }

    private func loadCompletionItemsIfNeeded() {
        let provider = completionProvider
        guard completionItems == nil || completionItemsProvider != provider else { return }
        completionItems = []
        completionItemsProvider = provider
        Task {
            guard let items = try? await api.fetchCompletions(workspaceId: workspace.id, provider: provider) else {
                if completionItemsProvider == provider { completionItems = nil }
                return
            }
            guard completionItemsProvider == provider else { return }
            withAnimation(.snappy(duration: 0.22)) { completionItems = items }
        }
    }

    private func acceptSuggestion(_ suggestion: ComposerSuggestion) {
        guard let active = activeAutocomplete else { return }

        switch suggestion {
        case .file(let match):
            let displayName = ComposerAutocomplete.disambiguate(match.path, in: completionFiles ?? [])
            draft = ComposerAutocomplete.inserting("#\(displayName)", into: draft, active: active)
            draftFileMentions.removeAll { $0.relativePath == match.path }
            draftFileMentions.append(FileMention(displayName: displayName, relativePath: match.path))
        case .item(let item):
            draft = ComposerAutocomplete.inserting(item.label, into: draft, active: active)
        }
        withAnimation(.snappy(duration: 0.22)) {
            activeAutocomplete = nil
        }
    }

    // MARK: - Send

    private func sendMessage(images: [ImageAttachment]) {
        let content = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty || !images.isEmpty else { return }

        let targetSessionId = session.sessionId
        let mentions = ComposerAutocomplete.pruneMentions(draftFileMentions, text: content)
        let fileMentions = mentions.isEmpty ? nil : mentions
        draft = ""
        draftAttachments = []
        draftFileMentions = []

        let caps = selectedCapabilities
        let levels = caps?.thinkingLevels ?? []
        let supportsThinking = !levels.isEmpty
        let supportsPlanMode = caps?.planMode ?? true
        // Fast mode is gated per model; never send it for a model that can't use it.
        let supportsFastMode = selectedModel?.supportsFastMode ?? false

        let effectiveThinking: ThinkingLevel = {
            guard supportsThinking else { return thinkingLevel }
            if levels.contains(thinkingLevel) { return thinkingLevel }
            if levels.contains(.high) { return .high }
            return levels[0]
        }()

        let options = MessageOptions(
            planMode: supportsPlanMode ? (planModeEnabled ? true : nil) : nil,
            model: selectedModelId.isEmpty ? nil : selectedModelId,
            thinkingLevel: supportsThinking ? effectiveThinking : nil,
            fastMode: (supportsFastMode && fastModeEnabled) ? true : nil,
            outputStyle: isOutputStyleLocked ? nil : effectiveOutputStyle
        )

        // Show the message in the transcript immediately; the server echo
        // confirms delivery, a send failure marks it Not delivered with Retry.
        transcriptFollow.resume()
        let localId = store.appendOptimisticUserMessage(
            content: content,
            images: images.isEmpty ? nil : images,
            fileMentions: fileMentions,
            options: options,
            sessionId: targetSessionId
        )

        Task {
            let sent = await store.send?(.userMessage(
                content: content,
                images: images.isEmpty ? nil : images,
                fileMentions: fileMentions,
                options: options,
                sessionId: targetSessionId,
                clientMessageId: localId
            )) ?? false

            if sent {
                // Bump history token so any in-flight REST fetch won't overwrite the
                // user_message echo that the backend is about to broadcast.
                store.bumpHistoryToken(for: targetSessionId)
            } else {
                store.markSendFailed(localId)
            }
        }
    }

    private func respondToTool(pending: PendingToolInput, result: ToolInputResult) {
        Task {
            let sent = await store.send?(.toolInputResponse(
                requestId: pending.requestId,
                toolName: pending.toolName,
                result: result,
                sessionId: pending.sessionId
            )) ?? false

            switch result {
            case .approve, .answer:
                Haptics.notify(sent ? .success : .warning)
            case .reject, .dismiss:
                Haptics.notify(.warning)
            }

            if sent {
                store.clearPendingToolInputs()
                store.bumpHistoryToken(for: pending.sessionId)
                // Auto-disable plan mode toggle on approve
                if pending.toolName == "ExitPlanMode", case .approve = result {
                    planModeEnabled = false
                    store.setAgentPlanMode(false, for: pending.sessionId)
                }
            } else {
                store.recordFailedSend(FailedSend(
                    id: UUID().uuidString,
                    sessionId: pending.sessionId,
                    content: "Answer to the agent's question",
                    reason: "Disconnected from server",
                    pending: pending
                ))
            }
        }
    }

    // MARK: - Draft Persistence

    private func saveCurrentDraft() {
        draftStore.save(
            workspaceId: workspace.id,
            sessionId: session.sessionId,
            draft: .init(
                text: draft,
                attachments: draftAttachments.map(ChatDraftStore.Attachment.init)
            )
        )
    }

    private func restoreDraft(for sessionId: String) {
        if let saved = draftStore.restore(workspaceId: workspace.id, sessionId: sessionId) {
            draft = saved.text
            draftAttachments = saved.attachments.map(ImageAttachment.init)
        } else {
            // The session metadata may predate the first send.
            draft = store.hasUserMessage ? "" : session.draftPrompt ?? ""
            draftAttachments = []
        }
        applySessionRunOptions()
    }

    private static let scrollBottomTolerance: CGFloat = 96
    private static let bottomAnchorID = "chat-bottom-anchor"
    private var bottomAnchorID: String { Self.bottomAnchorID }

    private func scrollToBottomIfNeeded(_ proxy: ScrollViewProxy) {
        scrollToBottom(proxy, force: false)
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, force: Bool) {
        guard force || (transcriptFollow.followsBottom && !isTouchingTranscript && !findOpen) else { return }
        proxy.scrollTo(bottomAnchorID, anchor: .bottom)
    }

    /// Render the rest of the history above the current rows. The message
    /// that was on top stays in place (rows were inserted above it), or the
    /// bottom does when the whole transcript fit on screen.
    private func loadEarlierMessages() {
        guard hasEarlierMessages else { return }
        if transcriptFollow.followsBottom {
            pendingWindowScroll = .bottom
        } else if let topMessageId = renderedMessages.first?.id {
            pendingWindowScroll = .keepOnTop(topMessageId)
        }
        transcriptWindow.reveal(index: 0, in: store.messages)
    }
}

#Preview {
    NavigationStack {
        ChatView(
            workspace: Workspace(
                id: "ws-1", name: "san-antonio-v1", branch: "0xlny/ios-app",
                status: .idle, createdAt: "", activeSessionId: "sess-1",
                projectName: "hive", defaultBranch: "main"
            ),
            session: SessionMetadata(
                sessionId: "sess-1",
                providerSessionId: nil,
                claudeSessionId: nil,
                workspaceId: "ws-1",
                title: "Fix iOS navigation",
                createdAt: "2026-02-18T08:00:00.000Z",
                updatedAt: "2026-02-18T10:00:00.000Z",
                assistantMessageCount: 5,
                readAssistantMessageCount: 5,
                lockedProvider: "codex"
            ),
            store: ConversationStore()
        )
    }
    .environment(ModelCatalog())
    .environment(ProjectStore(storeCache: ConversationStoreCache()))
    .preferredColorScheme(.dark)
}

/// Reports whether a finger is currently down on the transcript List, via a
/// zero-duration UIKit long-press attached to the List's UICollectionView
/// (SwiftUI gestures on a List never fire for stationary touches).
/// Smooth find-navigation scrolling on the List's backing UICollectionView.
/// Estimated row heights can drift while the animation runs, so a completion
/// pass re-measures and settles with a short follow-up animation.
@MainActor
final class TranscriptScroller {
    weak var collectionView: UICollectionView?
    private var animator: UIViewPropertyAnimator?

    func cancelScroll() {
        animator?.stopAnimation(true)
        animator = nil
    }

    func scrollToItem(_ flatIndex: Int, expectedItemCount: Int, anchorRatio: Double) -> Bool {
        guard let cv = collectionView,
              totalItems(in: cv) == expectedItemCount,
              let indexPath = indexPath(forFlatIndex: flatIndex, in: cv),
              let target = targetOffset(in: cv, indexPath: indexPath, anchorRatio: anchorRatio)
        else { return false }
        cancelScroll()
        animate(cv, to: target, indexPath: indexPath, anchorRatio: anchorRatio, allowCorrection: true)
        return true
    }

    private func totalItems(in cv: UICollectionView) -> Int {
        (0..<cv.numberOfSections).reduce(0) { $0 + cv.numberOfItems(inSection: $1) }
    }

    private func indexPath(forFlatIndex flatIndex: Int, in cv: UICollectionView) -> IndexPath? {
        var remaining = flatIndex
        for section in 0..<cv.numberOfSections {
            let count = cv.numberOfItems(inSection: section)
            if remaining < count { return IndexPath(item: remaining, section: section) }
            remaining -= count
        }
        return nil
    }

    private func targetOffset(in cv: UICollectionView, indexPath: IndexPath, anchorRatio: Double) -> CGFloat? {
        guard let attrs = cv.layoutAttributesForItem(at: indexPath) else { return nil }
        let insets = cv.adjustedContentInset
        let visibleHeight = cv.bounds.height - insets.top - insets.bottom
        guard visibleHeight > 0 else { return nil }
        let anchorInContent = attrs.frame.minY + attrs.frame.height * CGFloat(anchorRatio)
        let raw = anchorInContent - insets.top - visibleHeight * CGFloat(anchorRatio)
        let minY = -insets.top
        let maxY = max(minY, cv.contentSize.height + insets.bottom - cv.bounds.height)
        return min(max(raw, minY), maxY)
    }

    private func animate(
        _ cv: UICollectionView,
        to target: CGFloat,
        indexPath: IndexPath,
        anchorRatio: Double,
        allowCorrection: Bool
    ) {
        let distance = abs(target - cv.contentOffset.y)
        guard distance > 1 else { return }
        let duration = min(0.55, 0.3 + Double(distance) / 6000)
        let animator = UIViewPropertyAnimator(
            duration: duration,
            controlPoint1: CGPoint(x: 0.3, y: 0),
            controlPoint2: CGPoint(x: 0.2, y: 1)
        )
        animator.addAnimations {
            cv.contentOffset = CGPoint(x: cv.contentOffset.x, y: target)
        }
        animator.addCompletion { [weak self, weak cv] position in
            guard position == .end, allowCorrection, let self, let cv else { return }
            MainActor.assumeIsolated {
                if let corrected = self.targetOffset(in: cv, indexPath: indexPath, anchorRatio: anchorRatio),
                   abs(corrected - cv.contentOffset.y) > 24 {
                    self.animate(cv, to: corrected, indexPath: indexPath, anchorRatio: anchorRatio, allowCorrection: false)
                }
            }
        }
        self.animator = animator
        animator.startAnimation()
    }
}

private struct TranscriptTouchProbe: UIViewRepresentable {
    let onChange: (Bool) -> Void
    var onCollectionView: ((UICollectionView) -> Void)? = nil

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onChange = onChange
        view.onCollectionView = onCollectionView
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.onChange = onChange
        uiView.onCollectionView = onCollectionView
    }

    final class ProbeView: UIView, UIGestureRecognizerDelegate {
        var onChange: ((Bool) -> Void)?
        var onCollectionView: ((UICollectionView) -> Void)?
        private weak var attachedTo: UIView?
        private var attachAttemptsRemaining = 0

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attachAttemptsRemaining = 20
            DispatchQueue.main.async { [weak self] in
                self?.attachIfNeeded()
            }
        }

        private func attachIfNeeded() {
            guard window != nil, attachedTo == nil else { return }
            guard let target = findCollectionView() else {
                attachAttemptsRemaining -= 1
                guard attachAttemptsRemaining > 0 else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.attachIfNeeded()
                }
                return
            }
            let press = UILongPressGestureRecognizer(target: self, action: #selector(pressChanged(_:)))
            press.minimumPressDuration = 0
            press.cancelsTouchesInView = false
            press.delegate = self
            target.addGestureRecognizer(press)
            attachedTo = target
            onCollectionView?(target)
        }

        private func findCollectionView() -> UICollectionView? {
            var ancestor = superview
            while let current = ancestor {
                var queue: [UIView] = [current]
                var visited = 0
                while !queue.isEmpty, visited < 500 {
                    let view = queue.removeFirst()
                    visited += 1
                    if let collection = view as? UICollectionView { return collection }
                    queue.append(contentsOf: view.subviews)
                }
                ancestor = current.superview
            }
            return nil
        }

        @objc private func pressChanged(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began:
                onChange?(true)
            case .ended, .cancelled, .failed:
                onChange?(false)
            default:
                break
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}

private struct PendingQuestionChip: View {
    let count: Int
    let onTap: () -> Void

    @AppStorage("hiveAccent") private var accentId = AccentOption.defaultId
    private var accent: Color {
        AccentOption(rawValue: accentId)?.color ?? AccentOption.violet.color
    }

    private var label: String {
        count == 1 ? "1 question waiting" : "\(count) questions waiting"
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                Image(systemName: "questionmark.bubble.fill")
                Text(label)
                    .font(.caption.weight(.semibold))
                Spacer(minLength: 4)
                Image(systemName: "chevron.up")
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(accent)
            .composerNoticeCard(tint: accent)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Reopens the agent's question.")
    }
}

private struct FailedSendRow: View {
    let failed: FailedSend
    let onRetry: () -> Void
    let onDiscard: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(WhisperColor.danger)
            VStack(alignment: .leading, spacing: 2) {
                Text(failed.reason)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(WhisperColor.danger)
                Text(failed.content)
                    .font(.caption)
                    .foregroundStyle(WhisperColor.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(action: onRetry) {
                Label("Retry", systemImage: "arrow.clockwise")
                    .labelStyle(.titleAndIcon)
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(WhisperColor.danger)
            Button(action: onDiscard) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(WhisperColor.textMuted)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Discard failed send")
        }
        .composerNoticeCard(tint: WhisperColor.danger)
    }
}

/// Saved messages are on screen but the latest ones couldn't be fetched, so a
/// stale transcript never passes for an up-to-date one. The whole row retries.
private struct HistorySyncFailedRow: View {
    let onRetry: () -> Void

    var body: some View {
        Button(action: onRetry) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                Text("Couldn't load the latest messages")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(WhisperColor.textSecondary)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                Label("Retry", systemImage: "arrow.clockwise")
                    .labelStyle(.titleAndIcon)
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(WhisperColor.warningForeground)
            // With the card's 10 pt vertical padding: a 44 pt tap target.
            .frame(minHeight: 24)
            .composerNoticeCard(tint: WhisperColor.warning)
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Couldn't load the latest messages")
        .accessibilityHint("Retries loading the conversation.")
    }
}

private extension ChatDraftStore.Attachment {
    init(_ image: ImageAttachment) {
        self.init(name: image.name, mediaType: image.mediaType, dataUrl: image.dataUrl)
    }
}

// MARK: - Transcript Rows

// A streaming flush rewrites the stream's text, timeline and reasoning every
// 50 ms. Only the in-progress turn's row and the scroll follower read those,
// so a flush re-renders them, never ChatView (composer included) or the
// finalized transcript.

private extension ConversationStore {
    /// Row of the in-progress turn: there while the session streams, and
    /// after it for as long as the turn's content has no finalized copy.
    /// The row carries the id its finalized message will have, so the List
    /// updates that cell in place when the turn ends instead of swapping a
    /// row of estimated height for one many screens tall.
    var liveTurnId: String? {
        guard isStreaming || streamingBubbleMessage != nil else { return nil }
        return streamingMessageId ?? "streaming"
    }

    /// The in-progress assistant turn as a message, while it has content and
    /// its finalized copy isn't in the transcript yet.
    var streamingBubbleMessage: ChatMessage? {
        // Keep a completed timeline visible while idle status is reconciled with REST.
        guard isStreaming || timeline != nil else { return nil }
        if let messageId = streamingMessageId, messages.contains(where: { $0.id == messageId }) {
            return nil
        }
        let hasContent = !currentText.isEmpty
            || !reasoningSegments.isEmpty || !activeToolCalls.isEmpty
            || !activeAgentActivities.isEmpty
        guard hasContent else { return nil }

        return ChatMessage(
            id: streamingMessageId ?? "streaming",
            sessionId: sessionId ?? "",
            role: .assistant,
            content: currentText,
            images: nil,
            toolCalls: activeToolCalls.isEmpty ? nil : activeToolCalls,
            agentActivities: activeAgentActivities.isEmpty ? nil : activeAgentActivities,
            reasoningSegments: reasoningSegments.isEmpty ? nil : reasoningSegments,
            timeline: timeline,
            timestamp: streamingStartedAt.map(ConversationStore.timestamp(from:)) ?? "",
            cancelled: nil,
            durationMs: nil
        )
    }
}

private struct TranscriptRow: Identifiable {
    let id: String
    /// Nil for the in-progress turn, which its row reads live from the store.
    let message: ChatMessage?
}

/// What the transcript's follow reacts to: a resize or a crossing of the
/// bottom tolerance, not every scrolled point.
private struct TranscriptGeometry: Equatable {
    let contentHeight: CGFloat
    let viewportHeight: CGFloat
    let isNearBottom: Bool
}

private struct TranscriptMessageRow: View {
    let row: TranscriptRow
    /// The row of the in-progress turn, whether or not it is finalized yet.
    let isLive: Bool
    let store: ConversationStore
    let pendingToolUseIds: Set<String>
    let findHighlight: MessageFindHighlight?
    let timelineExpansion: ConversationTimelineExpansion

    var body: some View {
        // Same spacing as two transcript rows.
        VStack(alignment: .leading, spacing: HiveSpacing.sm * 2) {
            if let message = row.message ?? store.streamingBubbleMessage {
                MessageBubble(
                    message: message,
                    isStreaming: row.message == nil && store.isStreaming,
                    pendingToolUseIds: pendingToolUseIds,
                    dismissedToolCallIds: store.dismissedToolCallIds,
                    sendState: store.sendState(for: message.id),
                    findHighlight: findHighlight,
                    onRetrySend: { Task { await store.retryOptimisticSend(message.id) } },
                    onDiscardSend: { store.discardOptimisticSend(message.id) }
                )
                .equatable()
                .environment(\.timelineExpansion, timelineExpansion)
            }
            if isLive, store.isStreaming {
                StreamingActivityIndicator(startedAt: store.streamingStartedAt)
            }
        }
    }
}

/// Scrolls with the transcript's own changes, in the same update as the rows
/// they add; the geometry observer then settles what layout resizes later.
private struct TranscriptBottomFollower: View {
    let store: ConversationStore
    let follow: () -> Void

    var body: some View {
        Color.clear
            .onChange(of: store.messages.count) { follow() }
            .onChange(of: store.currentText) { follow() }
            .onChange(of: store.reasoningSegments) { follow() }
            .onChange(of: store.activeToolCalls.count) { follow() }
            .onChange(of: store.activeAgentActivities.count) { follow() }
            .onChange(of: store.isStreaming) { _, isStreaming in
                if isStreaming { follow() }
            }
    }
}

/// Dots and elapsed time under the in-progress turn.
private struct StreamingActivityIndicator: View {
    let startedAt: Date?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { timeline in
            HStack(spacing: 6) {
                AgentActivityIndicator(dotSize: 3, spacing: 1.5)
                Text(elapsed(at: timeline.date))
                    .font(WhisperFont.mono(10))
                    .foregroundStyle(WhisperColor.textMuted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 2)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel(at: timeline.date))
        }
    }

    /// One natural-language label, bucketed to whole minutes so VoiceOver
    /// announces "Agent working, 2 minutes" instead of re-reading a
    /// sub-second timer.
    private func accessibilityLabel(at date: Date) -> String {
        guard let startedAt else { return "Agent working" }
        let minutes = Int(max(0, date.timeIntervalSince(startedAt))) / 60
        guard minutes >= 1 else { return "Agent working" }
        return "Agent working, \(minutes) minute\(minutes == 1 ? "" : "s")"
    }

    private func elapsed(at date: Date) -> String {
        guard let startedAt else {
            return "0.0s"
        }

        let elapsedMs = max(0, Int(date.timeIntervalSince(startedAt) * 1000))
        let totalSec = Double(elapsedMs) / 1000
        let min = Int(totalSec / 60)
        let sec = totalSec.truncatingRemainder(dividingBy: 60)
        let secFormatted = sec.formatted(.number.precision(.fractionLength(1)))
        let secLabel = min > 0 && sec < 10 ? "0\(secFormatted)" : secFormatted

        return min > 0 ? "\(min)m \(secLabel)s" : "\(secFormatted)s"
    }
}

/// Where to scroll once the List renders a grown transcript window.
private enum TranscriptWindowScroll {
    case keepOnTop(String)
    case bottom
    case findMatch(ConversationFindMatch)
}

/// Top row of a windowed transcript: scrolling to it, or tapping it, renders
/// the rest of the history.
private struct EarlierMessagesRow: View {
    let onLoad: () -> Void

    var body: some View {
        Button(action: onLoad) {
            Label("Earlier messages", systemImage: "arrow.up")
                .font(WhisperFont.scaled(12).weight(.medium))
                .foregroundStyle(WhisperColor.textMuted)
                .frame(maxWidth: .infinity)
                .padding(.vertical, HiveSpacing.sm)
        }
        .buttonStyle(.plain)
    }
}

private extension ImageAttachment {
    init(_ draftAttachment: ChatDraftStore.Attachment) {
        self.init(
            name: draftAttachment.name,
            mediaType: draftAttachment.mediaType,
            dataUrl: draftAttachment.dataUrl
        )
    }
}

private extension View {
    func chatTranscriptRow() -> some View {
        self
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowInsets(EdgeInsets(
                top: HiveSpacing.sm,
                leading: HiveSpacing.lg,
                bottom: HiveSpacing.sm,
                trailing: HiveSpacing.lg
            ))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }

    func chatTranscriptAnchorRow() -> some View {
        self
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: HiveSpacing.sm, trailing: 0))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }

    /// Tinted card shared by the notices stacked above the composer.
    func composerNoticeCard(tint: Color) -> some View {
        self
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(tint.opacity(0.12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(tint.opacity(0.3), lineWidth: 0.5)
                    )
            )
    }
}
