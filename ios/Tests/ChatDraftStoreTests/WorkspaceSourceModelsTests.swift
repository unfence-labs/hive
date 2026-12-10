import Foundation
import Testing
@testable import HiveMobileStoresCore

struct WorkspaceSourceModelsTests {
    private func json(_ source: CreateWorkspaceSource) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(source), as: UTF8.self)
    }

    @Test
    func encodesCreateSourceLikeTheBackendInput() throws {
        #expect(try json(.branch("feature/x")) == #"{"branch":"feature/x","kind":"branch"}"#)
        #expect(try json(.pr(12)) == #"{"kind":"pr","number":12}"#)
        #expect(try json(.issue(42)) == #"{"kind":"issue","number":42}"#)
    }

    @Test
    func decodesSourceListsWithInBandErrors() throws {
        let pulls = try JSONDecoder().decode(ProjectPullsResponse.self, from: Data("""
        {"pulls":[{"number":12,"title":"Add dark mode","branch":"feature/dark-mode","url":"https://github.com/acme/hive/pull/12","isDraft":true,"author":"ada","workspaceId":"ws-1","workspaceName":"lecce"}]}
        """.utf8))
        #expect(pulls.error == nil)
        #expect(pulls.pulls.first?.isDraft == true)
        #expect(pulls.pulls.first?.workspaceName == "lecce")
        #expect(pulls.pulls.first?.updatedAt == nil)

        let issues = try JSONDecoder().decode(ProjectIssuesResponse.self, from: Data("""
        {"issues":[],"error":"No GitHub remote"}
        """.utf8))
        #expect(issues.issues.isEmpty)
        #expect(issues.error == "No GitHub remote")

        let branches = try JSONDecoder().decode(ProjectBranchesResponse.self, from: Data("""
        {"branches":[{"name":"main"},{"name":"workspace/old","localOnly":true}]}
        """.utf8))
        #expect(branches.branches.map(\.name) == ["main", "workspace/old"])
        #expect(branches.branches[0].localOnly == nil)
        #expect(branches.branches[1].localOnly == true)
    }

    @Test
    func decodesArchivedWorkspaceItem() throws {
        let items = try JSONDecoder().decode([ArchivedWorkspaceItem].self, from: Data("""
        [{"id":"ws-1","name":"lecce","branch":"pr/12","source":{"kind":"pr","number":12,"crossRepository":true},"archivedAt":"2026-01-01T00:00:00.000Z","branchExists":false,"deletesBranch":true}]
        """.utf8))

        let item = try #require(items.first)
        #expect(item.id == "ws-1")
        #expect(item.source?.kind == "pr")
        #expect(item.source?.number == 12)
        #expect(item.branchExists == false)
        #expect(item.deletesBranch == true)
    }

    @Test
    func httpErrorShowsServerMessageFromJsonBody() {
        #expect(APIError.httpError(statusCode: 409, message: #"{"error":"Branch missing"}"#).errorDescription == "Branch missing")
        #expect(APIError.httpError(statusCode: 400, message: #"{"message":"Bad source"}"#).errorDescription == "Bad source")
        // Bodies without a usable message keep the raw status line.
        #expect(APIError.httpError(statusCode: 500, message: "boom").errorDescription == "HTTP 500: boom")
        #expect(APIError.httpError(statusCode: 500, message: #"{"error":"  "}"#).errorDescription == #"HTTP 500: {"error":"  "}"#)
    }
}
