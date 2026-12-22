import SwiftUI

private enum DashboardMetrics {
    static let gitRowMinHeight: CGFloat = 36
    /// Tiles the collapsed scripts block shows, the "+N more" tile included.
    static let collapsedScriptTiles = 4
}

enum ScriptDashboardActionKind {
    case start
    case stop
    case restart
}

struct ScriptDashboardAction {
    let scriptId: String
    let scriptName: String
    let kind: ScriptDashboardActionKind
    let wasRunning: Bool

    var title: String {
        switch kind {
        case .start:
            return "Run \(scriptName)?"
        case .stop:
            return "Stop \(scriptName)?"
        case .restart:
            return "Restart \(scriptName)?"
        }
    }

    var message: String {
        switch kind {
        case .start:
            return "This will run the \(scriptName) script."
        case .stop:
            return "This will stop the running \(scriptName) script."
        case .restart where wasRunning:
            return "This will stop the current \(scriptName) script and start it again."
        case .restart:
            return "This will run the \(scriptName) script again."
        }
    }

    var confirmTitle: String {
        switch kind {
        case .start:
            return "Run"
        case .stop:
            return "Stop"
        case .restart:
            return "Restart"
        }
    }

    var systemImage: String {
        switch kind {
        case .start:
            return "play.fill"
        case .stop:
            return "stop.fill"
        case .restart:
            return "arrow.clockwise"
        }
    }

    var isDestructive: Bool {
        kind == .stop
    }
}

struct WorkspaceDashboardPanel: View {
    let workspace: Workspace
    let branchInfo: BranchInfo?
    let diffStats: DiffStatResponse?
    let scriptsResponse: WorkspaceScriptsResponse?
    let liveScriptStatus: [String: ScriptStatusInfo]
    let prStatus: PrStatusResponse?
    let isStreaming: Bool
    let hasUnread: Bool
    let scriptsLoadFailed: Bool
    /// Script count last seen for this workspace's project, so the loading
    /// placeholder already takes the final height.
    var expectedScriptCount: Int? = nil
    @Binding var showsAllScripts: Bool
    let onScriptAction: (ScriptDashboardAction) -> Void
    var onScriptOpen: ((ScriptLogDestination) -> Void)? = nil
    var onDiffTap: ((String) -> Void)? = nil

    private var branchName: String {
        branchInfo?.name ?? workspace.branch
    }

    private var activityAccessibilityLabel: String {
        if isStreaming { return "Working" }
        if hasUnread { return "Unread" }
        return "Idle"
    }

    private var baseRefText: String {
        var parts: [String] = []
        if let defaultBranch = workspace.defaultBranch {
            parts.append("origin/\(defaultBranch)")
        }
        if let branchInfo, let syncedAt = Self.syncedTime(from: branchInfo.lastSyncedAt) {
            parts.append("synced \(syncedAt)")
        }
        return parts.joined(separator: " / ")
    }

    private var gitSummary: GitDashboardSummary {
        GitDashboardSummary(stats: diffStats)
    }

    private var prSummary: PullRequestDashboardSummary {
        PullRequestDashboardSummary(prStatus: prStatus)
    }

    private var scriptSummaries: [ScriptDashboardSummary] {
        ScriptDashboardSummary.build(
            config: scriptsResponse?.config,
            apiStatus: scriptsResponse?.status ?? [:],
            liveStatus: liveScriptStatus
        )
    }

    /// A project with more scripts than collapsed tiles gets the "+N more" /
    /// "Show less" toggle tile.
    private static func isCollapsible(scriptCount: Int) -> Bool {
        scriptCount > DashboardMetrics.collapsedScriptTiles
    }

    private var isCollapsed: Bool {
        Self.isCollapsible(scriptCount: scriptSummaries.count) && !showsAllScripts
    }

    private var visibleScripts: [ScriptDashboardSummary] {
        isCollapsed
            ? Array(scriptSummaries.prefix(DashboardMetrics.collapsedScriptTiles - 1))
            : scriptSummaries
    }

    private var hiddenScripts: [ScriptDashboardSummary] {
        Array(scriptSummaries.dropFirst(visibleScripts.count))
    }

    /// The loaded block's tile count, and at least one token so a project
    /// without scripts reserves the empty line's height.
    private var placeholderTokenCount: Int {
        let count = expectedScriptCount ?? 2
        guard Self.isCollapsible(scriptCount: count) else { return max(count, 1) }
        return showsAllScripts ? count + 1 : DashboardMetrics.collapsedScriptTiles
    }

    static func scriptCount(in response: WorkspaceScriptsResponse) -> Int {
        ScriptDashboardSummary.build(config: response.config, apiStatus: [:], liveStatus: [:]).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: HiveSpacing.lg) {
            header
            gitSummaryBlock
            scriptsBlock
        }
        .padding(.horizontal, HiveSpacing.lg)
        .padding(.vertical, HiveSpacing.lg)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(WhisperColor.hubCardFill)
                .stroke(WhisperColor.hubCardBorder, lineWidth: 0.5)
        )
        .padding(.horizontal, HiveSpacing.lg)
        .padding(.top, HiveSpacing.sm)
        .padding(.bottom, HiveSpacing.md)
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: HiveSpacing.md) {
            VStack(alignment: .leading, spacing: 6) {
                // One line each, always present: the branch and sync info
                // arrive after the push and must only change in place.
                Text(branchName)
                    .font(WhisperFont.mono(17, weight: .semibold))
                    .foregroundStyle(WhisperColor.text)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(baseRefText.isEmpty ? " " : baseRefText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(WhisperColor.textMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: HiveSpacing.sm)

            DashboardActivityIcon(
                isStreaming: isStreaming,
                hasUnread: hasUnread,
                accessibilityLabel: activityAccessibilityLabel
            )
        }
    }

    private var gitSummaryBlock: some View {
        VStack(alignment: .leading, spacing: HiveSpacing.sm) {
            DashboardSectionTitle(title: "Git")

            VStack(spacing: 0) {
                Button {
                    onDiffTap?("committed")
                } label: {
                    GitScopeRow(title: "Branch commit", scope: gitSummary.branch)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(onDiffTap == nil || !gitSummary.branch.hasChanges)
                DashboardRowDivider()
                Button {
                    onDiffTap?("uncommitted")
                } label: {
                    GitScopeRow(title: "Working tree", scope: gitSummary.workingTree)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(onDiffTap == nil || !gitSummary.workingTree.hasChanges)
                DashboardRowDivider()
                PullRequestRow(summary: prSummary)
            }
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(WhisperColor.surfaceSubtle)
            )
        }
    }

    private var scriptsBlock: some View {
        VStack(alignment: .leading, spacing: HiveSpacing.sm) {
            DashboardSectionTitle(title: "Scripts")

            if scriptsLoadFailed {
                DashboardEmptyLine(text: "Script status unavailable", color: WhisperColor.warningForeground)
            } else if scriptsResponse == nil {
                scriptsGrid {
                    ForEach(0..<placeholderTokenCount, id: \.self) { _ in
                        ScriptTokenPlaceholder()
                    }
                }
            } else if scriptSummaries.isEmpty {
                DashboardEmptyLine(text: "No scripts configured", color: WhisperColor.textMuted)
            } else {
                scriptsGrid {
                    ForEach(visibleScripts) { script in
                        Button {
                            onScriptOpen?(script.logDestination(workspace: workspace))
                        } label: {
                            ScriptStatusToken(script: script)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            let action = script.action
                            Button(role: action.isDestructive ? .destructive : nil) {
                                onScriptAction(action)
                            } label: {
                                Label(action.confirmTitle, systemImage: action.systemImage)
                            }
                        }
                        .accessibilityLabel("Open \(script.name) log")
                        .accessibilityHint(script.action.title)
                    }

                    if Self.isCollapsible(scriptCount: scriptSummaries.count) {
                        // No animation: the toggle tile moves to the end while
                        // new tiles fade into its slot, which overlapped texts.
                        Button {
                            Haptics.selection()
                            showsAllScripts.toggle()
                        } label: {
                            if isCollapsed {
                                DashboardMoreToken(hidden: hiddenScripts)
                            } else {
                                DashboardShowLessToken()
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .animation(.easeOut(duration: 0.2), value: scriptsResponse == nil)
    }

    private func scriptsGrid<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        LazyVGrid(
            columns: [
                GridItem(.flexible(), spacing: HiveSpacing.sm),
                GridItem(.flexible(), spacing: HiveSpacing.sm)
            ],
            alignment: .leading,
            spacing: HiveSpacing.sm,
            content: content
        )
    }

    private static let isoWithFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let iso: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter
    }()

    private static func syncedTime(from value: String) -> String? {
        let date = isoWithFractional.date(from: value) ?? iso.date(from: value)
        guard let date else { return nil }
        return timeFormatter.string(from: date)
    }
}

private struct DashboardActivityIcon: View {
    let isStreaming: Bool
    let hasUnread: Bool
    let accessibilityLabel: String

    var body: some View {
        Group {
            if isStreaming {
                AgentActivityIndicator(dotSize: 3.2, spacing: 1.6)
            } else if hasUnread {
                UnreadDot()
            } else {
                StatusDot()
            }
        }
        .frame(width: 18, height: 18)
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct DashboardSectionTitle: View {
    let title: String

    var body: some View {
        Text(title.uppercased())
            .font(.caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(WhisperColor.textMuted)
    }
}

private struct GitScopeRow: View {
    let title: String
    let scope: GitScopeDashboardSummary

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: HiveSpacing.md) {
            Text(title)
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(WhisperColor.textMuted)
                .lineLimit(1)
                .frame(width: 104, alignment: .leading)

            Text(scope.fileText)
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(scope.fileColor)
                .lineLimit(1)

            Spacer(minLength: HiveSpacing.sm)

            if scope.hasLineChanges {
                ChangePair(additions: scope.additions, deletions: scope.deletions)
            } else {
                Text(scope.statusText)
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(scope.statusColor)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, HiveSpacing.md)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: DashboardMetrics.gitRowMinHeight, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct PullRequestRow: View {
    let summary: PullRequestDashboardSummary

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: HiveSpacing.md) {
            Text("Pull Request")
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(WhisperColor.textMuted)
                .lineLimit(1)
                .frame(width: 104, alignment: .leading)

            if let destinationURL = summary.destinationURL {
                Link(destination: destinationURL) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(summary.title)
                            .font(.caption.monospacedDigit().weight(.medium))

                        Image(systemName: "arrow.up.right")
                            .font(.caption2.weight(.semibold))
                            .imageScale(.small)
                    }
                    .foregroundStyle(summary.titleColor)
                    .lineLimit(1)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open pull request \(summary.title)")
            } else {
                Text(summary.title)
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(summary.titleColor)
                    .lineLimit(1)
            }

            Spacer(minLength: HiveSpacing.sm)

            Text(summary.detail)
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(summary.color)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, HiveSpacing.md)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: DashboardMetrics.gitRowMinHeight, alignment: .leading)
        .accessibilityElement(children: summary.destinationURL == nil ? .combine : .contain)
    }
}

private struct ChangePair: View {
    let additions: Int
    let deletions: Int

    var body: some View {
        HStack(spacing: HiveSpacing.sm) {
            if additions > 0 {
                Text("+\(additions)")
                    .foregroundStyle(WhisperColor.success)
            }
            if deletions > 0 {
                Text("-\(deletions)")
                    .foregroundStyle(.red)
            }
        }
        .font(.caption.monospacedDigit().weight(.medium))
        .lineLimit(1)
    }
}

private struct DashboardRowDivider: View {
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Rectangle()
            .fill(WhisperColor.separator)
            .frame(height: 1 / displayScale)
            .padding(.horizontal, HiveSpacing.md)
    }
}

private extension View {
    /// Font, padding, and fill shared by every tile of the scripts block, so the
    /// loading, empty, and loaded states all take the same height.
    func scriptTileChrome() -> some View {
        font(.caption.monospacedDigit().weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(WhisperColor.surfaceSubtle)
            )
    }
}

private struct DashboardEmptyLine: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .foregroundStyle(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .scriptTileChrome()
    }
}

private struct ScriptStatusToken: View {
    let script: ScriptDashboardSummary

    var body: some View {
        HStack(spacing: 7) {
            ScriptStatusDot(summary: script)

            Text(script.name)
                .foregroundStyle(WhisperColor.text)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(script.statusText)
                .foregroundStyle(script.color)
                .lineLimit(1)
        }
        .scriptTileChrome()
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(script.color.opacity(script.status.state == .idle ? 0.10 : 0.22), lineWidth: 0.5)
        )
        .accessibilityElement(children: .combine)
    }
}

/// Loading stand-in: an empty line of text in the tile chrome, so it takes a
/// script token's height.
private struct ScriptTokenPlaceholder: View {
    var body: some View {
        Text(verbatim: " ")
            .frame(maxWidth: .infinity, alignment: .leading)
            .scriptTileChrome()
            .shimmer()
            .accessibilityHidden(true)
    }
}

private struct ScriptStatusDot: View {
    let summary: ScriptDashboardSummary

    var body: some View {
        Circle()
            .fill(summary.color)
            .frame(width: diameter, height: diameter)
            .frame(width: 11, height: 11)
    }

    private var diameter: CGFloat {
        switch summary.status.state {
        case .running, .done, .error:
            return 7
        case .idle:
            return 6
        }
    }
}

/// Counts the hidden scripts and flags the ones that need attention, so a
/// running or failed script never goes unnoticed while collapsed.
private struct DashboardMoreToken: View {
    let hidden: [ScriptDashboardSummary]

    private var failedCount: Int {
        hidden.filter { $0.status.state == .error }.count
    }

    private var runningCount: Int {
        hidden.filter { $0.status.state == .running }.count
    }

    var body: some View {
        HStack(spacing: 7) {
            Text("+\(hidden.count) more")
                .foregroundStyle(WhisperColor.textMuted)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            if failedCount > 0 {
                Text("\(failedCount) fail")
                    .foregroundStyle(.red)
                    .lineLimit(1)
            } else if runningCount > 0 {
                Text("\(runningCount) run")
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
            }
        }
        .scriptTileChrome()
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows every script")
    }
}

private struct DashboardShowLessToken: View {
    var body: some View {
        HStack(spacing: 7) {
            Text("Show less")
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "chevron.up")
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(WhisperColor.textMuted)
        .scriptTileChrome()
        .contentShape(Rectangle())
    }
}

private struct GitDashboardSummary {
    let branch: GitScopeDashboardSummary
    let workingTree: GitScopeDashboardSummary

    init(stats: DiffStatResponse?) {
        guard let stats else {
            branch = GitScopeDashboardSummary.loading()
            workingTree = GitScopeDashboardSummary.loading()
            return
        }

        branch = GitScopeDashboardSummary(files: stats.committed)
        workingTree = GitScopeDashboardSummary(files: stats.uncommitted)
    }
}

private struct GitScopeDashboardSummary {
    let isLoaded: Bool
    let fileCount: Int
    let additions: Int
    let deletions: Int

    var hasChanges: Bool {
        isLoaded && fileCount > 0
    }

    var hasLineChanges: Bool {
        hasChanges && (additions > 0 || deletions > 0)
    }

    var fileText: String {
        if !isLoaded { return "syncing" }
        if !hasChanges { return "-" }
        return "\(fileCount) file\(fileCount == 1 ? "" : "s")"
    }

    var fileColor: Color {
        hasChanges ? WhisperColor.text : WhisperColor.textMuted
    }

    var statusText: String {
        if hasChanges { return "changed" }
        return isLoaded ? "-" : "waiting"
    }

    var statusColor: Color {
        WhisperColor.textMuted
    }

    init(files: [DiffFileStat]) {
        isLoaded = true
        fileCount = Set(files.map(\.file)).count
        additions = files.reduce(0) { $0 + $1.additions }
        deletions = files.reduce(0) { $0 + $1.deletions }
    }

    private init(isLoaded: Bool, fileCount: Int, additions: Int, deletions: Int) {
        self.isLoaded = isLoaded
        self.fileCount = fileCount
        self.additions = additions
        self.deletions = deletions
    }

    static func loading() -> GitScopeDashboardSummary {
        GitScopeDashboardSummary(
            isLoaded: false,
            fileCount: 0,
            additions: 0,
            deletions: 0
        )
    }
}

private struct ScriptDashboardSummary: Identifiable {
    let id: String
    let name: String
    let isSetup: Bool
    let command: String?
    let status: ScriptStatusInfo

    var action: ScriptDashboardAction {
        ScriptDashboardAction(
            scriptId: id,
            scriptName: name,
            kind: actionKind,
            wasRunning: status.state == .running
        )
    }

    func logDestination(workspace: Workspace) -> ScriptLogDestination {
        ScriptLogDestination(
            workspace: workspace,
            scriptId: id,
            command: command,
            isSetup: isSetup,
            initialState: status.state,
            initialExitCode: status.exitCode
        )
    }

    var statusText: String {
        switch status.state {
        case .running:
            return "run"
        case .done:
            return "ok"
        case .error:
            if let exitCode = status.exitCode {
                return "fail \(exitCode)"
            }
            return "fail"
        case .idle:
            return "-"
        }
    }

    var color: Color {
        switch status.state {
        case .running:
            return Color.accentColor
        case .done:
            return WhisperColor.success
        case .error:
            return .red
        case .idle:
            return WhisperColor.textMuted
        }
    }

    private var actionKind: ScriptDashboardActionKind {
        switch status.state {
        case .running:
            return .stop
        case .done, .error:
            return .restart
        case .idle:
            return .start
        }
    }

    static func build(
        config: HiveConfig?,
        apiStatus: [String: ScriptStatusInfo],
        liveStatus: [String: ScriptStatusInfo]
    ) -> [ScriptDashboardSummary] {
        guard let scripts = config?.scripts else { return [] }

        var scriptIds: [String] = []
        if scripts.setup != nil {
            scriptIds.append("setup")
        }
        scriptIds.append(contentsOf: (scripts.run ?? [:]).keys.sorted())

        let mergedStatus = apiStatus.merging(liveStatus) { _, live in live }

        return scriptIds.map { id in
            let command = id == "setup" ? scripts.setup : scripts.run?[id]
            return ScriptDashboardSummary(
                id: id,
                name: id,
                isSetup: id == "setup",
                command: command,
                status: mergedStatus[id] ?? ScriptStatusInfo(state: .idle)
            )
        }
    }
}

private struct PullRequestDashboardSummary {
    let title: String
    let detail: String
    let titleColor: Color
    let color: Color
    let destinationURL: URL?

    init(prStatus: PrStatusResponse?) {
        guard let prStatus else {
            title = "-"
            detail = "Loading"
            titleColor = WhisperColor.textMuted
            color = WhisperColor.textMuted
            destinationURL = nil
            return
        }
        if let error = prStatus.error, !error.isEmpty {
            title = "-"
            detail = "Fetch error"
            titleColor = WhisperColor.textMuted
            color = .red
            destinationURL = nil
            return
        }
        guard let pr = prStatus.pr else {
            title = "-"
            detail = "No PR"
            titleColor = WhisperColor.textMuted
            color = WhisperColor.textMuted
            destinationURL = nil
            return
        }

        let prefix = "#\(pr.number)"
        let display = HubPrStatusDisplay(pr: pr)
        destinationURL = Self.destinationURL(from: pr.url)
        title = prefix
        detail = display.dashboardDetail
        titleColor = WhisperColor.text
        color = display.color
    }

    private static func destinationURL(from rawURL: String) -> URL? {
        guard
            let url = URL(string: rawURL),
            let scheme = url.scheme?.lowercased(),
            scheme == "https" || scheme == "http"
        else {
            return nil
        }
        return url
    }
}

#Preview {
    WorkspaceDashboardPanel(
        workspace: Workspace(
            id: "ws1",
            name: "algiers",
            branch: "debug-ios-build-failure",
            status: .idle,
            createdAt: "2026-05-20T10:00:00.000Z",
            activeSessionId: nil,
            projectName: "hive",
            defaultBranch: "main"
        ),
        branchInfo: BranchInfo(name: "debug-ios-build-failure", lastSyncedAt: "2026-05-20T14:32:00.000Z"),
        diffStats: DiffStatResponse(
            committed: [
                DiffFileStat(file: "ios/HiveMobile/Views/Chat/ChatView.swift", additions: 42, deletions: 8, status: .modified, renamedFrom: nil)
            ],
            uncommitted: [
                DiffFileStat(file: "ios/HiveMobile/Views/Chat/WorkspaceConversationsView.swift", additions: 86, deletions: 26, status: .modified, renamedFrom: nil)
            ]
        ),
        scriptsResponse: WorkspaceScriptsResponse(
            config: HiveConfig(
                scripts: HiveConfigScripts(setup: "npm install", run: ["dev": "npm run dev", "test": "npm test", "lint": "npm run lint", "worker": "npm run worker", "build": "npm run build"]),
                port: nil
            ),
            status: ["dev": ScriptStatusInfo(state: .running), "setup": ScriptStatusInfo(state: .done), "worker": ScriptStatusInfo(state: .error, exitCode: 1)]
        ),
        liveScriptStatus: [:],
        prStatus: PrStatusResponse(pr: nil, error: nil),
        isStreaming: true,
        hasUnread: false,
        scriptsLoadFailed: false,
        showsAllScripts: .constant(false),
        onScriptAction: { _ in },
        onScriptOpen: { _ in }
    )
    .frame(height: 260)
    .hiveScreenBackground()
    .preferredColorScheme(.dark)
}
