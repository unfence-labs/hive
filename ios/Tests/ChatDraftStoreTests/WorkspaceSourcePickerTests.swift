import Foundation
import Testing
@testable import HiveMobileStoresCore

struct WorkspaceSourcePickerTests {
    private let pulls = [
        ProjectPullItem(
            number: 12, title: "Add dark mode", branch: "feature/dark-mode", url: "https://github.com/acme/hive/pull/12",
            isDraft: false, author: "ada", updatedAt: nil, workspaceId: nil, workspaceName: nil
        ),
        ProjectPullItem(
            number: 15, title: "Refactor login", branch: "refactor/login", url: "https://github.com/acme/hive/pull/15",
            isDraft: true, author: "linus", updatedAt: nil, workspaceId: "ws-1", workspaceName: "lecce"
        ),
    ]

    private let branches = [
        ProjectBranchItem(name: "main", localOnly: false, workspaceId: nil, workspaceName: nil),
        ProjectBranchItem(name: "workspace/old", localOnly: true, workspaceId: nil, workspaceName: nil),
        ProjectBranchItem(name: "feature/dark-mode", localOnly: nil, workspaceId: "ws-2", workspaceName: "milan"),
    ]

    private let issues = [
        ProjectIssueItem(number: 42, title: "Login button unresponsive", url: "https://github.com/acme/hive/issues/42", author: "grace", updatedAt: nil),
    ]

    private func sections(_ tab: WorkspaceSourceTab, _ query: String = "") -> [WorkspaceSourceSection] {
        WorkspaceSourcePicker.sections(tab: tab, query: query, pulls: pulls, branches: branches, issues: issues)
    }

    private func rowIds(_ sections: [WorkspaceSourceSection]) -> [String] {
        sections.flatMap(\.rows).map(\.id)
    }

    @Test
    func pullRowsCarryDraftGlyphAndCheckedOutWorkspace() throws {
        let rows = try #require(sections(.pulls).first).rows

        #expect(rows.map(\.id) == ["pr-12", "pr-15"])
        #expect(rows[0].glyph == .pr)
        #expect(rows[0].prefix == "#12")
        #expect(rows[0].detail == "ada")
        #expect(rows[0].workspaceId == nil)
        #expect(rows[0].source == .pr(12))
        // A checked-out PR opens its workspace and shows its name instead of the author.
        #expect(rows[1].glyph == .prDraft)
        #expect(rows[1].detail == "lecce")
        #expect(rows[1].workspaceId == "ws-1")
    }

    @Test(arguments: [
        ("dark", ["pr-12"]),
        ("LINUS", ["pr-15"]),
        ("refactor/", ["pr-15"]),
        ("#15", ["pr-15"]),
    ])
    func pullSearchMatchesTitleAuthorBranchAndNumber(query: String, expected: [String]) {
        #expect(rowIds(sections(.pulls, query)) == expected)
    }

    @Test
    func unknownNumberOffersManualRow() throws {
        let rows = try #require(sections(.pulls, "#99").first).rows

        #expect(rows.map(\.id) == ["pr-manual-99"])
        #expect(rows[0].label == "Pull request #99")
        #expect(rows[0].prefix == "#99")
        #expect(rows[0].source == .pr(99))

        let issueRows = try #require(sections(.issues, "7").first).rows
        #expect(issueRows.map(\.id) == ["issue-manual-7"])
        #expect(issueRows[0].label == "Issue #7")
        #expect(issueRows[0].source == .issue(7))
    }

    @Test
    func knownNumberOffersNoManualRow() {
        #expect(rowIds(sections(.pulls, "12")) == ["pr-12"])
        #expect(rowIds(sections(.issues, "#42")) == ["issue-42"])
    }

    @Test
    func branchesGroupExistingThenRemoteThenLocal() {
        let result = sections(.branches)

        #expect(result.map(\.title) == ["Existing", "Remote", "Local"])
        #expect(rowIds(result) == ["branch-feature/dark-mode", "branch-main", "branch-workspace/old"])
        let existing = result[0].rows[0]
        #expect(existing.workspaceId == "ws-2")
        #expect(existing.detail == "milan")
        #expect(result[1].rows[0].source == .branch("main"))
    }

    @Test
    func branchSearchDropsEmptyGroups() {
        let result = sections(.branches, "old")

        #expect(result.map(\.title) == ["Local"])
        #expect(rowIds(result) == ["branch-workspace/old"])
    }

    @Test
    func noMatchYieldsNoSections() {
        #expect(sections(.issues, "nothing matches").isEmpty)
    }

    @Test
    func githubUrlOfProjectRepoJumpsToItem() throws {
        let pull = try #require(WorkspaceSourcePicker.githubReference(
            in: "https://github.com/acme/hive/pull/77",
            projectURL: "https://github.com/acme/hive.git"
        ))
        #expect(pull.tab == .pulls)
        #expect(pull.query == "#77")

        // Owner and repo match case-insensitively, including SSH remotes.
        let issue = try #require(WorkspaceSourcePicker.githubReference(
            in: "https://github.com/Acme/Hive/issues/5#issuecomment-1",
            projectURL: "git@github.com:acme/hive.git"
        ))
        #expect(issue.tab == .issues)
        #expect(issue.query == "#5")
    }

    @Test
    func foreignOrNonGithubInputIsKeptAsQuery() {
        #expect(WorkspaceSourcePicker.githubReference(
            in: "https://github.com/other/hive/pull/77",
            projectURL: "https://github.com/acme/hive"
        ) == nil)
        #expect(WorkspaceSourcePicker.githubReference(
            in: "https://github.com/acme/hive/pull/77",
            projectURL: nil
        ) == nil)
        #expect(WorkspaceSourcePicker.githubReference(
            in: "dark mode",
            projectURL: "https://github.com/acme/hive"
        ) == nil)
    }

    @Test
    func archivesMatchNameBranchAndSourceNumber() {
        let prSource = WorkspaceSource(
            kind: "pr", branch: "feature/dark-mode", number: 12, title: nil, url: nil, baseBranch: nil, crossRepository: nil
        )
        let items = [
            ArchivedWorkspaceItem(
                id: "a1", name: "lecce", branch: "workspace/lecce", source: nil,
                archivedAt: "2026-01-01T00:00:00.000Z", branchExists: true, deletesBranch: true
            ),
            ArchivedWorkspaceItem(
                id: "a2", name: "milan", branch: "feature/dark-mode", source: prSource,
                archivedAt: "2026-01-02T00:00:00.000Z", branchExists: false, deletesBranch: false
            ),
        ]

        #expect(WorkspaceSourcePicker.archives(items, matching: "").map(\.id) == ["a1", "a2"])
        #expect(WorkspaceSourcePicker.archives(items, matching: "LECCE").map(\.id) == ["a1"])
        #expect(WorkspaceSourcePicker.archives(items, matching: "dark-mode").map(\.id) == ["a2"])
        #expect(WorkspaceSourcePicker.archives(items, matching: "#12").map(\.id) == ["a2"])
    }

    @Test
    func archivedGlyphFollowsSourceKind() {
        #expect(WorkspaceSourceGlyph(sourceKind: "pr") == .pr)
        #expect(WorkspaceSourceGlyph(sourceKind: "issue") == .issue)
        #expect(WorkspaceSourceGlyph(sourceKind: "branch") == .branch)
        #expect(WorkspaceSourceGlyph(sourceKind: nil) == .branch)
    }
}
