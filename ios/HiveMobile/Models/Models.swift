import Foundation

// MARK: - Model Catalog

struct ProviderCapabilities: Codable, Equatable {
    let thinkingLevels: [ThinkingLevel]
    let outputStyles: [OutputStyle]?
    let planMode: Bool
    let blockingTools: Bool
    let completions: Bool
    let goals: Bool?
}

extension ProviderCapabilities {
    private enum CodingKeys: String, CodingKey {
        case thinkingLevels, outputStyles, planMode, blockingTools, completions, goals
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawThinkingLevels = try container.decode([String].self, forKey: .thinkingLevels)
        let rawOutputStyles = try container.decodeIfPresent([String].self, forKey: .outputStyles)

        thinkingLevels = rawThinkingLevels.compactMap(ThinkingLevel.init(rawValue:))
        outputStyles = rawOutputStyles?.compactMap(OutputStyle.init(rawValue:))
        planMode = try container.decode(Bool.self, forKey: .planMode)
        blockingTools = try container.decode(Bool.self, forKey: .blockingTools)
        completions = try container.decode(Bool.self, forKey: .completions)
        goals = try container.decodeIfPresent(Bool.self, forKey: .goals)
    }
}

struct ModelCatalogEntry: Codable, Identifiable, Equatable {
    let id: String
    let label: String
    let provider: String
    let providerLabel: String
    let unavailableReason: String?
    let isDefault: Bool?
    let capabilities: ProviderCapabilities
    let contextWindow: Int?
    /// Whether this model supports Claude fast mode.
    let supportsFastMode: Bool?
}

struct ModelCatalogResponse: Codable {
    let models: [ModelCatalogEntry]
    let defaultModelId: String
}

// MARK: - Enums

enum WorkspaceStatus: String, Codable {
    case idle
    case busy
}

enum MessageRole: String, Codable {
    case user
    case assistant
}

enum PRState: String, Codable {
    case open
    case draft
    case merged
    case closed
}

enum MergeableState: String, Codable {
    case clean
    case conflict
    case blocked
    case unstable
    case unknown
}

enum ChecksStatus: String, Codable {
    case pending
    case success
    case failure
    case cancelled
}

enum ReviewStatus: String, Codable {
    case approved
    case changes_requested
    case review_required
}

enum DiffFileStatus: String, Codable {
    case added
    case modified
    case deleted
    case renamed
}

// MARK: - Account Status

struct AccountStatusResponse: Codable {
    let ghInstalled: Bool
    let authenticated: Bool
    let user: AccountUser?
}

struct AccountUser: Codable {
    let login: String
    let name: String?
    let email: String?
    let avatarUrl: String?
}

// MARK: - Project & Workspace

struct Project: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let url: String?
    let createdAt: String
    var workspaces: [Workspace]
    var hasFavicon: Bool? = nil
    var faviconVersion: String? = nil
}

struct Workspace: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let branch: String
    let status: WorkspaceStatus
    let createdAt: String
    var lastActivityAt: String? = nil
    let activeSessionId: String?
    let projectName: String?
    let defaultBranch: String?
    var sessionCount: Int? = nil
    var projectId: String? = nil
    var hasFavicon: Bool? = nil
    var source: WorkspaceSource? = nil
    var draftPrompt: String? = nil
}

/// Present when the workspace was created from a branch, PR, or issue.
struct WorkspaceSource: Codable, Hashable {
    let kind: String  // "branch" | "pr" | "issue" — kept as String so unknown kinds never fail decoding
    let branch: String?
    let number: Int?
    let title: String?
    let url: String?
    let baseBranch: String?  // PR base branch, present for "pr" kind
    let crossRepository: Bool?  // true for fork PRs: the branch is a local copy of the PR head
}

// MARK: - Workspace sources and archives

/// `source` body of `POST /api/projects/:id/workspaces`, mirroring
/// `CreateWorkspaceSourceInput` in `backend/src/types.ts`.
enum CreateWorkspaceSource: Encodable, Hashable {
    case branch(String)
    case pr(Int)
    case issue(Int)

    private enum CodingKeys: String, CodingKey {
        case kind, branch, number
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .branch(let branch):
            try container.encode("branch", forKey: .kind)
            try container.encode(branch, forKey: .branch)
        case .pr(let number):
            try container.encode("pr", forKey: .kind)
            try container.encode(number, forKey: .number)
        case .issue(let number):
            try container.encode("issue", forKey: .kind)
            try container.encode(number, forKey: .number)
        }
    }
}

/// Item of `GET /api/projects/:id/branches`.
struct ProjectBranchItem: Decodable, Hashable {
    let name: String
    /// True when the branch only exists in the local bare repo. Omitted when
    /// the remote is unreachable.
    let localOnly: Bool?
    /// Set when the branch is already checked out in an existing workspace.
    let workspaceId: String?
    let workspaceName: String?
}

/// Item of `GET /api/projects/:id/pulls`.
struct ProjectPullItem: Decodable, Hashable {
    let number: Int
    let title: String
    let branch: String
    let url: String
    let isDraft: Bool
    let author: String?
    let updatedAt: String?
    /// Set when the PR head branch is already checked out in a workspace.
    let workspaceId: String?
    let workspaceName: String?
}

/// Item of `GET /api/projects/:id/issues`.
struct ProjectIssueItem: Decodable, Hashable {
    let number: Int
    let title: String
    let url: String
    let author: String?
    let updatedAt: String?
}

struct ProjectBranchesResponse: Decodable {
    let branches: [ProjectBranchItem]
}

/// `error` is set (with empty `pulls`) when GitHub could not be queried.
struct ProjectPullsResponse: Decodable {
    let pulls: [ProjectPullItem]
    let error: String?
}

/// `error` is set (with empty `issues`) when GitHub could not be queried.
struct ProjectIssuesResponse: Decodable {
    let issues: [ProjectIssueItem]
    let error: String?
}

/// Item of `GET /api/projects/:id/archives`.
struct ArchivedWorkspaceItem: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
    let branch: String
    let source: WorkspaceSource?
    let archivedAt: String
    /// False when the kept branch no longer exists; restore is refused.
    let branchExists: Bool
    /// True when deleting the archive also deletes its Hive-owned branch.
    let deletesBranch: Bool
}

// MARK: - UI Preferences

struct SidebarProjectFolder: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let projectIds: [String]
}

struct SidebarProjectFoldersState: Codable, Equatable {
    let folders: [SidebarProjectFolder]
    let folderOpenState: [String: Bool]

    static let empty = SidebarProjectFoldersState(folders: [], folderOpenState: [:])
}

struct UiPreferencesPayload: Codable {
    let sidebar: SidebarProjectFoldersState

    static let empty = UiPreferencesPayload(sidebar: .empty)
}

// MARK: - Branch & PR

struct PullRequestInfo: Codable {
    let number: Int
    let url: String
    let state: PRState
    let mergeable: Bool?
    let mergeableState: MergeableState
    let checksStatus: ChecksStatus
    let checksPassed: Int?
    let checksTotal: Int?
    let reviewStatus: ReviewStatus?
}

struct BranchInfo: Codable {
    let name: String
    let lastSyncedAt: String
}

struct PrStatusResponse: Codable {
    let pr: PullRequestInfo?
    let error: String?
}

// MARK: - Session & Chat

struct SessionMetadata: Codable, Hashable, Identifiable {
    let sessionId: String
    let providerSessionId: String?
    let claudeSessionId: String?
    let workspaceId: String
    let title: String?
    let createdAt: String
    let updatedAt: String
    let assistantMessageCount: Int
    let readAssistantMessageCount: Int
    let lockedProvider: String?
    /// Session surface; absent means a regular chat session. Mobile hides
    /// "terminal" sessions, which only exist on the desktop client.
    let kind: String?
    let lastRunOptions: MessageOptions?
    /// Server-owned composer seed, retained until the first user message.
    let draftPrompt: String?

    var id: String { sessionId }

    var displayTitle: String {
        guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return "Untitled Conversation"
        }
        return title
    }

    init(
        sessionId: String,
        providerSessionId: String?,
        claudeSessionId: String?,
        workspaceId: String,
        title: String?,
        createdAt: String,
        updatedAt: String,
        assistantMessageCount: Int,
        readAssistantMessageCount: Int,
        lockedProvider: String?,
        kind: String? = nil,
        lastRunOptions: MessageOptions? = nil,
        draftPrompt: String? = nil
    ) {
        self.sessionId = sessionId
        self.providerSessionId = providerSessionId
        self.claudeSessionId = claudeSessionId
        self.workspaceId = workspaceId
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.assistantMessageCount = assistantMessageCount
        self.readAssistantMessageCount = readAssistantMessageCount
        self.lockedProvider = lockedProvider
        self.kind = kind
        self.lastRunOptions = lastRunOptions
        self.draftPrompt = draftPrompt
    }
}

struct ImageAttachment: Codable, Equatable {
    let name: String
    let mediaType: String
    let dataUrl: String
}

struct FileMention: Codable, Equatable {
    let displayName: String
    let relativePath: String
}

// MARK: - Composer Completions

/// One `/command` or `@agent` completion scanned by the backend. Mirrors
/// `CompletionItem` in `backend/src/types.ts`; `source` stays a raw string so
/// new backend sources decode without breaking.
struct CompletionItem: Codable, Equatable, Identifiable {
    let type: String
    let name: String
    let label: String
    let replacementLabel: String?
    let description: String?
    let argumentHint: String?
    let source: String

    var id: String { "\(type)-\(source)-\(name)" }
}

struct CompletionsResponse: Codable {
    let items: [CompletionItem]
}

struct FileCompletionsResponse: Codable {
    let files: [String]
}

struct ToolCall: Codable, Equatable, Identifiable {
    let id: String
    let name: String
    let input: String
    let output: String?
    let parentToolUseId: String?
    let isError: Bool?

    init(id: String, name: String, input: String, output: String?, parentToolUseId: String?, isError: Bool? = nil) {
        self.id = id
        self.name = name
        self.input = input
        self.output = output
        self.parentToolUseId = parentToolUseId
        self.isError = isError
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        input = try container.decode(String.self, forKey: .input)
        parentToolUseId = try container.decodeIfPresent(String.self, forKey: .parentToolUseId)
        isError = try container.decodeIfPresent(Bool.self, forKey: .isError)
        // output can be a string or (rarely) a JSON array/object from the CLI — coerce to string
        if let str = try? container.decodeIfPresent(String.self, forKey: .output) {
            output = str
        } else if let raw = try? container.decodeIfPresent(AnyCodableValue.self, forKey: .output),
                  let data = try? JSONEncoder().encode(raw) {
            output = String(data: data, encoding: .utf8)
        } else {
            output = nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, input, output, parentToolUseId, isError
    }
}

struct ReasoningSegment: Codable, Equatable, Identifiable {
    let id: String
    let headline: String?
    let body: String?
}

/// Raw reasoning text of one provider block, persisted as the lossless source
/// the parsed `reasoningSegments` derive from (clients render segments only).
struct ReasoningBlock: Codable, Equatable, Identifiable {
    let id: String
    let text: String
}

struct ChatMessage: Codable, Equatable, Identifiable {
    let id: String
    let sessionId: String
    let role: MessageRole
    let content: String
    let images: [ImageAttachment]?
    let fileMentions: [FileMention]?
    let toolCalls: [ToolCall]?
    let agentActivities: [AgentActivity]?
    let goalCommand: Bool?
    let reasoningSegments: [ReasoningSegment]?
    let reasoningBlocks: [ReasoningBlock]?
    let timeline: [ConversationTimelineEntry]?
    let timestamp: String
    let cancelled: Bool?
    let errorDetail: String?
    let durationMs: Int?
    let inputTokens: Int?
    let outputTokens: Int?
    let contextUsedTokens: Int?
    let contextWindowTokens: Int?
    /// Client-generated id of the optimistic send this message confirms, if any.
    let clientMessageId: String?

    init(id: String, sessionId: String, role: MessageRole, content: String,
         images: [ImageAttachment]?, fileMentions: [FileMention]? = nil,
         toolCalls: [ToolCall]?, agentActivities: [AgentActivity]? = nil,
         goalCommand: Bool? = nil,
         reasoningSegments: [ReasoningSegment]? = nil,
         reasoningBlocks: [ReasoningBlock]? = nil,
         timeline: [ConversationTimelineEntry]? = nil,
         timestamp: String, cancelled: Bool?, errorDetail: String? = nil,
         durationMs: Int?,
         inputTokens: Int? = nil, outputTokens: Int? = nil,
         contextUsedTokens: Int? = nil, contextWindowTokens: Int? = nil,
         clientMessageId: String? = nil) {
        self.id = id
        self.sessionId = sessionId
        self.role = role
        self.content = content
        self.images = images
        self.fileMentions = fileMentions
        self.toolCalls = toolCalls
        self.agentActivities = agentActivities
        self.goalCommand = goalCommand
        self.reasoningSegments = reasoningSegments
        self.reasoningBlocks = reasoningBlocks
        self.timeline = timeline
        self.timestamp = timestamp
        self.cancelled = cancelled
        self.errorDetail = errorDetail
        self.durationMs = durationMs
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.contextUsedTokens = contextUsedTokens
        self.contextWindowTokens = contextWindowTokens
        self.clientMessageId = clientMessageId
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        sessionId = try container.decode(String.self, forKey: .sessionId)
        role = try container.decode(MessageRole.self, forKey: .role)
        content = try container.decode(String.self, forKey: .content)
        images = try container.decodeIfPresent([ImageAttachment].self, forKey: .images)
        fileMentions = try container.decodeIfPresent([FileMention].self, forKey: .fileMentions)
        toolCalls = try container.decodeIfPresent([ToolCall].self, forKey: .toolCalls)
        agentActivities = try container.decodeIfPresent([AgentActivity].self, forKey: .agentActivities)
        goalCommand = try container.decodeIfPresent(Bool.self, forKey: .goalCommand)
        reasoningSegments = try container.decodeIfPresent([ReasoningSegment].self, forKey: .reasoningSegments)
        reasoningBlocks = try container.decodeIfPresent([ReasoningBlock].self, forKey: .reasoningBlocks)
        timeline = try container.decodeIfPresent([ConversationTimelineEntry].self, forKey: .timeline)
        timestamp = try container.decode(String.self, forKey: .timestamp)
        cancelled = try container.decodeIfPresent(Bool.self, forKey: .cancelled)
        errorDetail = try container.decodeIfPresent(String.self, forKey: .errorDetail)
        // durationMs may arrive as Int or Double from the backend
        if let intVal = try? container.decodeIfPresent(Int.self, forKey: .durationMs) {
            durationMs = intVal
        } else if let doubleVal = try? container.decodeIfPresent(Double.self, forKey: .durationMs) {
            durationMs = Int(doubleVal)
        } else {
            durationMs = nil
        }
        if let intVal = try? container.decodeIfPresent(Int.self, forKey: .inputTokens) {
            inputTokens = intVal
        } else if let doubleVal = try? container.decodeIfPresent(Double.self, forKey: .inputTokens) {
            inputTokens = Int(doubleVal)
        } else {
            inputTokens = nil
        }
        if let intVal = try? container.decodeIfPresent(Int.self, forKey: .outputTokens) {
            outputTokens = intVal
        } else if let doubleVal = try? container.decodeIfPresent(Double.self, forKey: .outputTokens) {
            outputTokens = Int(doubleVal)
        } else {
            outputTokens = nil
        }
        if let intVal = try? container.decodeIfPresent(Int.self, forKey: .contextUsedTokens) {
            contextUsedTokens = intVal
        } else if let doubleVal = try? container.decodeIfPresent(Double.self, forKey: .contextUsedTokens) {
            contextUsedTokens = Int(doubleVal)
        } else {
            contextUsedTokens = nil
        }
        if let intVal = try? container.decodeIfPresent(Int.self, forKey: .contextWindowTokens) {
            contextWindowTokens = intVal
        } else if let doubleVal = try? container.decodeIfPresent(Double.self, forKey: .contextWindowTokens) {
            contextWindowTokens = Int(doubleVal)
        } else {
            contextWindowTokens = nil
        }
        clientMessageId = try container.decodeIfPresent(String.self, forKey: .clientMessageId)
    }

    private enum CodingKeys: String, CodingKey {
        case id, sessionId, role, content, images, fileMentions, toolCalls, agentActivities
        case goalCommand
        case timeline, reasoningSegments, reasoningBlocks, timestamp, cancelled, errorDetail, durationMs
        case inputTokens, outputTokens, contextUsedTokens, contextWindowTokens
        case clientMessageId
    }
}

extension ChatMessage {
    var clipboardText: String { content }
}

// MARK: - Diff

struct DiffFileStat: Codable, Equatable, Identifiable {
    let file: String
    let additions: Int
    let deletions: Int
    let status: DiffFileStatus
    let renamedFrom: String?

    var id: String { file }
}

struct DiffResponse: Codable {
    let diff: String
    let omittedFileCount: Int
}

struct WorkspaceFileContentResponse: Codable {
    let content: String
    let path: String
}

struct DiffStatResponse: Codable, Equatable {
    let committed: [DiffFileStat]
    let uncommitted: [DiffFileStat]
}

// MARK: - Scripts

enum ScriptState: String, Codable {
    case idle
    case running
    case done
    case error
}

struct HiveConfigScripts: Codable {
    let setup: String?
    let run: [String: String]?
}

struct HiveConfig: Codable {
    let scripts: HiveConfigScripts?
    let port: Int?
}

struct ScriptStatusInfo: Codable, Equatable {
    let state: ScriptState
    let exitCode: Int?

    init(state: ScriptState, exitCode: Int? = nil) {
        self.state = state
        self.exitCode = exitCode
    }
}

struct WorkspaceScriptsResponse: Codable {
    let config: HiveConfig?
    let status: [String: ScriptStatusInfo]
}

// MARK: - Questions & Tool Input

struct QuestionOption: Codable {
    let label: String
    let description: String?
}

struct Question: Codable {
    let question: String
    let header: String?
    let multiSelect: Bool?
    let options: [QuestionOption]
}

struct QuestionAnswer: Codable {
    let questionIndex: Int
    let selectedOptions: [Int]
    let customText: String?
}

struct QuestionInput: Codable {
    let question: String
    let options: [QuestionOption]
    let multiSelect: Bool?
}

enum ThinkingLevel: String, Codable, CaseIterable {
    case none, minimal, low, medium, high, xhigh, max, ultra

    var label: String {
        switch self {
        case .none: "None"
        case .minimal: "Min"
        case .low: "Low"
        case .medium: "Med"
        case .high: "High"
        case .xhigh: "xHigh"
        case .max: "Max"
        case .ultra: "Ultra"
        }
    }

    /// Next level within the given supported list (wraps around).
    /// If the current value isn't in the list, returns the first supported level.
    func next(in supported: [ThinkingLevel]) -> ThinkingLevel {
        guard !supported.isEmpty else { return self }
        guard let idx = supported.firstIndex(of: self) else { return supported[0] }
        return supported[(idx + 1) % supported.count]
    }
}

enum OutputStyle: String, Codable, CaseIterable {
    case `default`, proactive, concise, explanatory, learning, friendly, pragmatic, none

    var label: String { rawValue.capitalized }

    func resolved(in supported: [OutputStyle]) -> OutputStyle? {
        guard !supported.isEmpty else { return nil }
        if supported.contains(self) { return self }
        if supported.contains(.default) { return .default }
        return supported[0]
    }
}

struct MessageOptions: Codable, Hashable {
    let planMode: Bool?
    let model: String?
    let thinkingLevel: ThinkingLevel?
    /// Claude fast mode: high-speed configuration (lower latency, higher cost) for models that support it.
    let fastMode: Bool?
    /// Provider-native response style, fixed when the conversation starts.
    let outputStyle: OutputStyle?
}

extension MessageOptions {
    private enum CodingKeys: String, CodingKey {
        case planMode, model, thinkingLevel, fastMode, outputStyle
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawThinkingLevel = try container.decodeIfPresent(String.self, forKey: .thinkingLevel)
        let rawOutputStyle = try container.decodeIfPresent(String.self, forKey: .outputStyle)

        planMode = try container.decodeIfPresent(Bool.self, forKey: .planMode)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        thinkingLevel = rawThinkingLevel.flatMap(ThinkingLevel.init(rawValue:))
        fastMode = try container.decodeIfPresent(Bool.self, forKey: .fastMode)
        outputStyle = rawOutputStyle.flatMap(OutputStyle.init(rawValue:))
    }
}

// MARK: - Automation

enum AutomationRunStatus: String, Codable {
    case running
    case success
    case failure
}

struct AutomationTrigger: Codable, Hashable {
    let type: String
    let expression: String
}

struct AutomationAction: Codable, Hashable {
    let type: String
    let agentId: String
    let userPromptId: String?
    let userPromptInline: String?
}

struct AutomationNotification: Codable, Hashable {
    let onComplete: Bool
    let onFailure: Bool
}

struct Automation: Codable, Hashable, Identifiable {
    let id: String
    let name: String
    let enabled: Bool
    let projectId: String?
    let trigger: AutomationTrigger
    let action: AutomationAction
    let notification: AutomationNotification
    let workspacePath: String?
    let lastRunId: String?
    let lastRunAt: String?
    let lastRunStatus: AutomationRunStatus?
    let createdAt: String
    let updatedAt: String
}

struct AutomationRun: Codable, Hashable, Identifiable {
    let id: String
    let automationId: String
    let status: AutomationRunStatus
    let sessionId: String
    let startedAt: String
    let completedAt: String?
    let durationMs: Int?
    let summary: String?
    let error: String?
}

struct AutomationRunLog: Codable {
    let messages: [ChatMessage]
    let systemPrompt: String?
}

struct PromptTemplate: Codable, Identifiable {
    let id: String
    let name: String
    let type: String
    let content: String
    let createdAt: String
    let updatedAt: String
}

// MARK: - Task Tracking

enum TaskStatus: String {
    case pending
    case inProgress = "in_progress"
    case completed
    case failed
    case declined
}

struct TrackedTask: Identifiable, Equatable {
    let id: String
    var subject: String
    var description: String?
    var activeForm: String?
    var status: TaskStatus
    var isCreating: Bool
}

struct TaskCounts: Equatable {
    let total: Int
    let completed: Int
    let inProgress: Int
    let pending: Int
}

enum TaskTrackerSource: Equatable {
    case taskTools
    case codexPlan
}

enum TaskTrackerStatus: Equatable {
    case live
    case unconfirmed
}

struct TasksState: Equatable {
    let tasks: [TrackedTask]
    let currentTask: TrackedTask?
    let counts: TaskCounts
    let trackerSource: TaskTrackerSource?
    let trackerStatus: TaskTrackerStatus

    static let empty = TasksState(
        tasks: [],
        currentTask: nil,
        counts: TaskCounts(total: 0, completed: 0, inProgress: 0, pending: 0),
        trackerSource: nil,
        trackerStatus: .live
    )
}

// MARK: - Background Agents
//
// Mirrors `frontend/src/hooks/useBackgroundAgents.ts`.

struct BackgroundAgent: Identifiable, Equatable {
    let toolId: String
    let subagentType: String
    let description: String
    let model: String?
    let isRunning: Bool

    var id: String { toolId }
}

struct BackgroundAgentsState: Equatable {
    let agents: [BackgroundAgent]
    let runningCount: Int

    static let empty = BackgroundAgentsState(agents: [], runningCount: 0)
}
