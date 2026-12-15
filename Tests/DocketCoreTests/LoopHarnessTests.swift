import Testing
import Foundation
@testable import DocketCore

private let snapshot = Data(#"""
{
  "projects": [
    {"id": "p1", "name": "web", "sources": [{"id": "s1", "name": "web", "repo": {"remote": "github.com/acme/web"}}],
     "worktrees": [{"id": "w1", "repos": [{"branch": "web-398-command-palette"}]},
                   {"id": "w2", "repos": [{"branch": "review-1302-snap-nodes"}]},
                   {"id": "w3", "repos": [{"branch": "spike-offline-sync"}]}]},
    {"id": "p2", "name": "api", "sources": [{"id": "s2", "name": "api", "repo": {"remote": "github.com/acme/api"}}], "worktrees": []}
  ],
  "bindings": [
    {"hostId": "other", "projectId": "p1", "sources": {"s1": "/elsewhere/web"}, "worktrees": {}},
    {"hostId": "host_1", "projectId": "p1", "sources": {"s1": "/dev/web"},
     "worktrees": {"w1": [{"repoRoot": "/dev/web", "path": "/loop/worktrees/p1/w1/web"}]}}
  ],
  "threads": [
    {"id": "t1", "title": "Command palette", "projectId": "p1", "worktreeId": "w1", "unread": false, "updatedAt": 1791000000000,
     "running": true, "pending": {"kind": "question", "questions": [{"prompt": "Which shortcut?"}]}},
    {"id": "t2", "title": "Review #1302", "projectId": "p1", "worktreeId": "w2", "unread": true, "updatedAt": 1791000100000,
     "running": false, "pending": null},
    {"id": "t3", "title": "Offline sync", "projectId": "p1", "worktreeId": "w3", "running": true,
     "pending": {"kind": "command"}},
    {"id": "t4", "title": "Old run", "projectId": "p1", "worktreeId": "w3", "failed": true, "running": false},
    {"id": "t5", "title": "API chores", "projectId": "p2", "worktreeId": null, "unread": false, "running": false},
    {"id": "t6", "title": "Review api PR 812 · rate-limits", "projectId": "p2", "worktreeId": null, "running": false}
  ]
}
"""#.utf8)

@Suite("n8n Loop harness")
struct LoopHarnessTests {
    let workspaces = try! LoopHarness.workspaces(from: snapshot, hostID: "host_1")

    func workspace(_ id: String) -> Workspace { workspaces.first { $0.worktreeId == id }! }

    @Test("one workspace per worktree, plus a project checkout that has threads")
    func shape() {
        #expect(workspaces.map(\.worktreeId) == ["w1", "w2", "w3", "thread:t6", "checkout:p2"])
        let palette = workspace("w1")
        #expect(palette.repo == "web")
        #expect(palette.shortBranch == "web-398-command-palette")
        #expect(palette.path == "/loop/worktrees/p1/w1/web")
        #expect(palette.ticketID == "WEB-398")
        #expect(workspace("checkout:p2").repo == "api")
    }

    @Test("a thread on the project checkout that names a PR becomes its own workspace linked to that PR")
    func prThread() {
        let review = workspace("thread:t6")
        #expect(review.linkedPR?.number == 812)
        #expect(review.repo == "api")
        #expect(review.agents.map(\.paneKey) == ["t6"])
        #expect(workspace("checkout:p2").agents.map(\.paneKey) == ["t5"])
        #expect(LoopHarness.prNumber(in: "Fix #45 and more") == 45)
        #expect(LoopHarness.prNumber(in: "Prep 2026 roadmap") == nil)
    }

    @Test("thread states: questions and approvals need me, then running, failed, unread and idle")
    func states() {
        #expect(workspace("w1").mainAgent?.state == "waiting")
        #expect(workspace("w1").mainAgent?.lastAssistantMessage == "Which shortcut?")
        #expect(workspace("w3").agents.map(\.state) == ["permission", "failed"])
        #expect(workspace("w2").mainAgent?.state == "done")
        #expect(workspace("w2").unread)
        #expect(workspace("checkout:p2").mainAgent?.state == "idle")
        #expect(AgentRules.need(for: workspace("w2"), matched: false)?.urgency == .agentResult)
        #expect(AgentRules.need(for: workspace("checkout:p2"), matched: false) == nil)
    }

    @Test("Start work copies the prompt, naming the branch when there is no worktree yet")
    func handOff() {
        let review = WorkRef(repo: "acme/web", prNumber: 1400, branch: "review-1400-dark-mode", isReview: true)
        #expect(LoopHarness.handOffText(review, prompt: "/pr-review url", workspace: nil)
            == "Work in a worktree on branch `review-1400-dark-mode` from the head of PR #1400 in acme/web.\n\n/pr-review url")
        #expect(LoopHarness.handOffText(review, prompt: "go", workspace: workspace("w2")) == "go")
        #expect(LoopHarness.handOffText(review, prompt: "go", workspace: workspace("w1")) == nil, "busy thread gets nothing")
    }

    @Test("reads the running Loop app", .enabled(if: ProcessInfo.processInfo.environment["DOCKET_LIVE"] != nil))
    func live() async throws {
        let workspaces = try await LoopHarness().listWorkspaces()
        for ws in workspaces {
            print("LIVE \(ws.repo) \(ws.shortBranch) \(ws.agents.map(\.state)) \(ws.displayName)")
        }
        #expect(!workspaces.isEmpty)
    }
}
