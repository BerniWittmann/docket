import AppKit
import Foundation

/// Reads n8n Loop's threads from its local database. Loop has no API for other apps, so Start work copies the prompt
/// for you to paste into Loop instead of starting the agent itself.
public struct LoopHarness: Harness {
    public static let dataFolder = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Application Support/n8n Loop")

    public var dataFolder: URL
    /// Receives the text Start work hands over. The default puts it on the clipboard.
    public var handOff: @MainActor @Sendable (String) -> Void

    public init(dataFolder: URL = LoopHarness.dataFolder,
                handOff: @escaping @MainActor @Sendable (String) -> Void = LoopHarness.copyToClipboard) {
        self.dataFolder = dataFolder
        self.handOff = handOff
    }

    @MainActor
    public static func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    public func listWorkspaces() async throws -> [Workspace] {
        let folder = dataFolder
        return try await Task.detached {
            let reader = try Self.reader(dataFolder: folder)
            guard let json = try reader.firstCell(Self.snapshotQuery) else { throw SourceError.message("Unexpected Loop response") }
            let hostID = (try? String(contentsOf: folder.appending(path: "host-id"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return try Self.workspaces(from: Data(json.utf8), hostID: hostID)
        }.value
    }

    public func findWorkspace(for ref: WorkRef) async throws -> Workspace? {
        ref.find(in: try await listWorkspaces())
    }

    /// Copies the prompt, naming the branch when Loop still has to create the worktree. A busy thread gets nothing.
    public func startWork(_ ref: WorkRef, agent: String?, prompt: String?) async throws {
        guard agent != nil, let prompt,
              let text = Self.handOffText(ref, prompt: prompt, workspace: try await findWorkspace(for: ref)) else { return }
        await handOff(text)
    }

    /// Loop can't be told which thread to show; the app brings Loop to the front.
    public func open(_ workspace: Workspace) async throws {}

    static func handOffText(_ ref: WorkRef, prompt: String, workspace: Workspace?) -> String? {
        if let workspace {
            return workspace.agents.contains { $0.state != "idle" && $0.state != "done" } ? nil : prompt
        }
        guard let branch = ref.branch, !branch.isEmpty else { return prompt }
        let base = ref.isReview && ref.prNumber != nil ? " from the head of PR #\(ref.prNumber!)" : ""
        return "Work in a worktree on branch `\(branch)`\(base) in \(ref.repo).\n\n\(prompt)"
    }

    static func reader(dataFolder: URL) throws -> PostgresReader {
        let pid = try? String(contentsOf: dataFolder.appending(path: "database/pg/postmaster.pid"), encoding: .utf8)
        let lines = pid?.components(separatedBy: "\n") ?? []
        guard lines.count > 3, let port = UInt16(lines[3].trimmingCharacters(in: .whitespaces)) else {
            throw SourceError.message("n8n Loop is not running")
        }
        // Loop's fixed login for its own local database, from its source.
        return PostgresReader(port: port, user: "postgres", password: "loop-local-pg", database: "postgres")
    }

    /// Live threads with their state, the projects and where their folders are, as one JSON document. A thread is
    /// running while it holds a lease, and waits on the user while an approval or question in its journal has no answer.
    static let snapshotQuery = """
        WITH bot_projects AS (
          SELECT b->>'projectId' AS id FROM documents,
            json_array_elements(CASE WHEN json_typeof(body::json->'bots') = 'array' THEN body::json->'bots' ELSE '[]' END) b
          WHERE name = 'bots.json'
        ), events AS (
          SELECT j.thread_id, j.idx, e FROM thread_journal j,
            json_array_elements(CASE WHEN json_typeof(j.body->'events') = 'array' THEN j.body->'events' ELSE '[]' END) e
        )
        SELECT json_build_object(
          'projects', (SELECT coalesce(json_agg(json_build_object(
              'id', data->'id', 'name', data->'name', 'sources', data->'sources', 'worktrees', data->'worktrees')), '[]')
            FROM records WHERE kind = 'projects'),
          'bindings', (SELECT coalesce(json_agg(data), '[]') FROM records WHERE kind = 'hostBindings'),
          'threads', (SELECT coalesce(json_agg(json_build_object(
              'id', t.data->'id', 'title', t.data->'title', 'projectId', t.data->'projectId', 'worktreeId', t.data->'worktreeId',
              'unread', t.data->'unread', 'failed', t.data->'failed', 'updatedAt', t.data->'updatedAt',
              'running', EXISTS (SELECT 1 FROM thread_leases l WHERE l.thread_id = t.data->>'id'
                AND l.expires_at > (extract(epoch FROM now()) * 1000)::bigint),
              'pending', (SELECT r.e->'action' FROM events r WHERE r.thread_id = t.data->>'id'
                AND r.e->>'type' = 'approval.request'
                AND NOT EXISTS (SELECT 1 FROM events s WHERE s.thread_id = r.thread_id
                  AND s.e->>'type' = 'approval.resolved' AND s.e->>'requestId' = r.e->>'requestId')
                ORDER BY r.idx LIMIT 1))), '[]')
            FROM records t
            WHERE t.kind = 'threads' AND t.data->>'archivedAt' IS NULL AND t.data->>'reviewOf' IS NULL
              AND t.data->>'privateTo' IS NULL AND t.data->>'automationId' IS NULL
              AND t.data->>'projectId' NOT IN (SELECT id FROM bot_projects WHERE id IS NOT NULL))
        )::text
        """

    struct Snapshot: Decodable {
        struct Project: Decodable {
            struct Source: Decodable {
                struct Repo: Decodable { var remote: String? }
                var id: String
                var name: String?
                var repo: Repo?
            }
            struct Worktree: Decodable {
                struct Repo: Decodable { var branch: String? }
                var id: String
                var repos: [Repo]?
            }
            var id: String
            var name: String?
            var sources: [Source]?
            var worktrees: [Worktree]?
        }
        struct Binding: Decodable {
            struct Folder: Decodable { var path: String }
            var hostId: String?
            var projectId: String
            var sources: [String: String]?
            var worktrees: [String: [Folder]]?
        }
        struct Thread: Decodable {
            struct Action: Decodable {
                struct Question: Decodable { var prompt: String? }
                var kind: String?
                var questions: [Question]?
            }
            var id: String
            var title: String?
            var projectId: String
            var worktreeId: String?
            var unread: Bool?
            var failed: Bool?
            var updatedAt: Double?
            var running: Bool
            var pending: Action?
        }
        var projects: [Project]
        var bindings: [Binding]
        var threads: [Thread]
    }

    /// One workspace per Loop worktree, plus one per project checkout that has threads. Its agents are its threads.
    /// A checkout thread whose title names a PR gets a workspace of its own, since the checkout's branch can't link it.
    static func workspaces(from data: Data, hostID: String?) throws -> [Workspace] {
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        let threads = Dictionary(grouping: snapshot.threads) { "\($0.projectId):\($0.worktreeId ?? "")" }
        return snapshot.projects.flatMap { project -> [Workspace] in
            let binding = snapshot.bindings.first { $0.projectId == project.id && $0.hostId == hostID }
                ?? snapshot.bindings.first { $0.projectId == project.id }
            let source = project.sources?.first
            let repo = source?.repo?.remote?.split(separator: "/").last.map(String.init) ?? source?.name ?? project.name ?? ""
            let checkoutPath = source.flatMap { binding?.sources?[$0.id] } ?? ""
            var result = (project.worktrees ?? []).map { worktree in
                workspace(id: worktree.id, repo: repo, path: binding?.worktrees?[worktree.id]?.first?.path ?? "",
                          branch: worktree.repos?.first?.branch ?? "", name: project.name ?? repo,
                          threads: threads["\(project.id):\(worktree.id)"] ?? [])
            }
            let checkout = threads["\(project.id):"] ?? []
            let branch = checkout.isEmpty ? "" : currentBranch(at: checkoutPath)
            for thread in checkout {
                guard let number = prNumber(in: thread.title ?? "") else { continue }
                var ws = workspace(id: "thread:\(thread.id)", repo: repo, path: checkoutPath, branch: branch,
                                   name: project.name ?? repo, threads: [thread])
                ws.linkedPR = .init(number: number)
                result.append(ws)
            }
            let rest = checkout.filter { prNumber(in: $0.title ?? "") == nil }
            if !rest.isEmpty {
                result.append(workspace(id: "checkout:\(project.id)", repo: repo, path: checkoutPath,
                                        branch: branch, name: project.name ?? repo, threads: rest))
            }
            return result
        }
    }

    static func workspace(id: String, repo: String, path: String, branch: String, name: String,
                          threads: [Snapshot.Thread]) -> Workspace {
        let agents = threads.map { thread in
            let updated = thread.updatedAt.map { Date(timeIntervalSince1970: $0 / 1000) }
            return AgentStatus(state: state(of: thread), paneKey: thread.id, agentType: nil,
                               lastAssistantMessage: thread.pending?.questions?.first?.prompt ?? thread.title,
                               stateStartedAt: updated, updatedAt: updated)
        }
        let latest = threads.max { ($0.updatedAt ?? 0) < ($1.updatedAt ?? 0) }
        return Workspace(worktreeId: id, repo: repo, path: path, branch: branch, displayName: latest?.title ?? name,
                         unread: agents.contains { $0.state == "done" }, lastActivityAt: agents.compactMap(\.updatedAt).max(),
                         agents: agents)
    }

    /// The PR a thread title names, as `PR 123` or `#123`.
    static func prNumber(in title: String) -> Int? {
        guard let match = title.firstMatch(of: /(?:\bPR\s+#?|#)(\d+)\b/) else { return nil }
        return Int(match.1)
    }

    static func state(of thread: Snapshot.Thread) -> String {
        if thread.running, let pending = thread.pending { return pending.kind == "question" ? "waiting" : "permission" }
        if thread.running { return "working" }
        if thread.failed == true { return "failed" }
        return thread.unread == true ? "done" : "idle"
    }

    /// The branch checked out in a project's own folder, from `.git/HEAD`.
    static func currentBranch(at path: String) -> String {
        guard !path.isEmpty, let head = try? String(contentsOfFile: path + "/.git/HEAD", encoding: .utf8),
              head.hasPrefix("ref: ") else { return "" }
        return String(head.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
