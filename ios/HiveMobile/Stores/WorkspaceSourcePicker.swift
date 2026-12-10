import Foundation

/// Tabs of the "New workspace from…" sheet, mirroring the desktop
/// `NewWorkspaceFromDialog`.
enum WorkspaceSourceTab: String, CaseIterable, Identifiable {
    case pulls
    case branches
    case issues

    var id: String { rawValue }

    var label: String {
        switch self {
        case .pulls: "Pull requests"
        case .branches: "Branches"
        case .issues: "Issues"
        }
    }

    var searchPrompt: String {
        switch self {
        case .pulls, .issues: "Search by title, number, or author"
        case .branches: "Search branches"
        }
    }

    var glyph: WorkspaceSourceGlyph {
        switch self {
        case .pulls: .pr
        case .branches: .branch
        case .issues: .issue
        }
    }

    var loadErrorTitle: String {
        switch self {
        case .pulls: "Couldn't load pull requests"
        case .branches: "Couldn't load branches"
        case .issues: "Couldn't load issues"
        }
    }

    var emptyTitle: String {
        switch self {
        case .pulls: "No open pull requests"
        case .branches: "No branches"
        case .issues: "No open issues"
        }
    }
}

/// Leading glyph of a source or archived-workspace row.
enum WorkspaceSourceGlyph: Hashable {
    case pr
    case prDraft
    case branch
    case issue

    /// Glyph of an archived workspace, from its persisted source kind.
    init(sourceKind: String?) {
        switch sourceKind {
        case "pr": self = .pr
        case "issue": self = .issue
        default: self = .branch
        }
    }
}

struct WorkspaceSourceRow: Identifiable, Hashable {
    let id: String
    let glyph: WorkspaceSourceGlyph
    var prefix: String? = nil
    let label: String
    var detail: String? = nil
    /// Set when the branch or PR is already checked out: the row opens that
    /// workspace instead of creating one.
    var workspaceId: String? = nil
    let source: CreateWorkspaceSource
}

/// Rows of the active tab; only the branches tab groups them under titles.
struct WorkspaceSourceSection: Identifiable, Hashable {
    let title: String?
    let rows: [WorkspaceSourceRow]

    var id: String { title ?? "rows" }
}

/// Row building and search for the "New workspace from…" and "Restore
/// workspace…" sheets, ported from the desktop dialogs.
enum WorkspaceSourcePicker {
    /// Trimmed, lowercased query without its leading "#".
    static func normalizedQuery(_ query: String) -> String {
        var normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasPrefix("#") { normalized.removeFirst() }
        return normalized.lowercased()
    }

    static func sections(
        tab: WorkspaceSourceTab,
        query: String,
        pulls: [ProjectPullItem],
        branches: [ProjectBranchItem],
        issues: [ProjectIssueItem]
    ) -> [WorkspaceSourceSection] {
        let normalized = normalizedQuery(query)
        let number = normalized.allSatisfy { $0.isASCII && $0.isNumber } ? Int(normalized) : nil

        switch tab {
        case .pulls:
            var rows = pulls
                .filter { matches(normalized, [String($0.number), $0.title, $0.branch, $0.author]) }
                .map { pull in
                    WorkspaceSourceRow(
                        id: "pr-\(pull.number)",
                        glyph: pull.isDraft ? .prDraft : .pr,
                        prefix: "#\(pull.number)",
                        label: pull.title,
                        // Checked-out PRs open their workspace: surface its name like the branches tab does.
                        detail: pull.workspaceId != nil ? pull.workspaceName : pull.author,
                        workspaceId: pull.workspaceId,
                        source: .pr(pull.number)
                    )
                }
            if let number, !pulls.contains(where: { $0.number == number }) {
                rows.append(manualRow(number: number, isPull: true))
            }
            return rows.isEmpty ? [] : [WorkspaceSourceSection(title: nil, rows: rows)]

        case .branches:
            // Checked-out branches (tap opens the workspace) first, then the
            // creatable ones: remote, then local-only.
            let filtered = branches.filter { matches(normalized, [$0.name]) }
            let groups: [(title: String, items: [ProjectBranchItem])] = [
                ("Existing", filtered.filter { $0.workspaceId != nil }),
                ("Remote", filtered.filter { $0.workspaceId == nil && $0.localOnly != true }),
                ("Local", filtered.filter { $0.workspaceId == nil && $0.localOnly == true }),
            ]
            return groups.compactMap { group -> WorkspaceSourceSection? in
                guard !group.items.isEmpty else { return nil }
                let rows = group.items.map { branch in
                    WorkspaceSourceRow(
                        id: "branch-\(branch.name)",
                        glyph: .branch,
                        label: branch.name,
                        detail: branch.workspaceName,
                        workspaceId: branch.workspaceId,
                        source: .branch(branch.name)
                    )
                }
                return WorkspaceSourceSection(title: group.title, rows: rows)
            }

        case .issues:
            var rows = issues
                .filter { matches(normalized, [String($0.number), $0.title, $0.author]) }
                .map { issue in
                    WorkspaceSourceRow(
                        id: "issue-\(issue.number)",
                        glyph: .issue,
                        prefix: "#\(issue.number)",
                        label: issue.title,
                        detail: issue.author,
                        source: .issue(issue.number)
                    )
                }
            if let number, !issues.contains(where: { $0.number == number }) {
                rows.append(manualRow(number: number, isPull: false))
            }
            return rows.isEmpty ? [] : [WorkspaceSourceSection(title: nil, rows: rows)]
        }
    }

    /// Archived workspaces whose name, branch, or source number matches `query`.
    static func archives(_ items: [ArchivedWorkspaceItem], matching query: String) -> [ArchivedWorkspaceItem] {
        let normalized = normalizedQuery(query)
        return items.filter { item in
            matches(normalized, [item.name, item.branch, item.source?.number.map { String($0) }])
        }
    }

    /// Where a pasted GitHub PR or issue URL jumps to: its tab and a "#<number>"
    /// query. Nil unless the URL belongs to the project's own repository, so a
    /// foreign URL never silently targets the same-numbered item here.
    static func githubReference(
        in value: String,
        projectURL: String?
    ) -> (tab: WorkspaceSourceTab, query: String)? {
        guard let projectURL,
              let reference = captures(of: referencePattern, in: value),
              let repo = captures(of: projectRepoPattern, in: projectURL),
              reference[0].lowercased() == repo[0].lowercased(),
              reference[1].lowercased() == repo[1].lowercased()
        else { return nil }
        let tab: WorkspaceSourceTab = reference[2] == "pull" ? .pulls : .issues
        return (tab, "#\(reference[3])")
    }

    // MARK: - Private

    private static func matches(_ normalizedQuery: String, _ fields: [String?]) -> Bool {
        normalizedQuery.isEmpty || fields.contains { $0?.lowercased().contains(normalizedQuery) == true }
    }

    /// Row offered when the typed number matches no fetched PR or issue.
    private static func manualRow(number: Int, isPull: Bool) -> WorkspaceSourceRow {
        WorkspaceSourceRow(
            id: "\(isPull ? "pr" : "issue")-manual-\(number)",
            glyph: isPull ? .pr : .issue,
            prefix: "#\(number)",
            label: "\(isPull ? "Pull request" : "Issue") #\(number)",
            source: isPull ? .pr(number) : .issue(number)
        )
    }

    private static let referencePattern = try! NSRegularExpression(
        pattern: #"github\.com/([^/\s]+)/([^/\s]+)/(pull|issues)/(\d+)"#
    )

    private static let projectRepoPattern = try! NSRegularExpression(
        pattern: #"github\.com[/:]([^/\s]+)/([^/\s]+?)(?:\.git)?/?$"#
    )

    private static func captures(of regex: NSRegularExpression, in text: String) -> [String]? {
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else {
            return nil
        }
        return (1..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
    }
}
