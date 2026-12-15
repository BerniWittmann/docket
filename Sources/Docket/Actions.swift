import AppKit
import DocketCore

/// Item actions shared by the keyboard, the menus and the detail pane. None of them write to GitHub or Linear.
@MainActor
enum Actions {
    /// The item's kind of work when it has one (reusing its workspace), else the agent app, Linear or the browser.
    static func primary(_ item: WorkItem, engine: InboxEngine) {
        if item.need.kind != nil {
            Task {
                await engine.startWork(item)
                if engine.actionError == nil { activateHarness(engine.settings.harness) }
            }
        } else if let workspace = item.workspace {
            openWorkspace(workspace, engine: engine)
        } else {
            openInBrowser(item)
        }
    }

    /// Names what the primary action does, such as "Re-review" or "Start ticket".
    static func primaryTitle(_ item: WorkItem, harness: HarnessKind) -> String {
        if let kind = item.need.kind { return item.need.urgency == .reReview ? "Re-review" : kind.title }
        if item.workspace != nil { return openTitle(harness) }
        if item.isTodo { return "Open in TickTick" }
        if item.ticket != nil && item.need.url == item.ticket?.url { return "Open in Linear" }
        return "Open in browser"
    }

    /// Spells out the primary action's exact step, for its tooltip.
    static func primaryHelp(_ item: WorkItem, engine: InboxEngine) -> String {
        let place = item.workspace.map { $0.shortBranch.isEmpty ? $0.displayName : $0.shortBranch }
        let app = engine.settings.harness.title
        guard let kind = item.need.kind else {
            switch primaryTitle(item, harness: engine.settings.harness) {
            case openTitle(engine.settings.harness): return "Opens \(place ?? "the workspace") in \(app)."
            case "Open in Linear": return "Opens \(item.linkedTicket?.identifier ?? "the ticket") in Linear."
            case "Open in TickTick": return "Opens the task in TickTick on the web."
            default: return "Opens \(item.url ?? "the link") in the browser."
            }
        }
        let work = engine.settings.work(kind)
        let prompt = PromptTemplate.fill(work.prompt, item: item)
        let reusesWorkspace = kind == .continueTicket && item.workspace != nil
        if engine.settings.harness == .loop { return loopHelp(item, prompt: prompt, reusesWorkspace: reusesWorkspace, place: place, engine: engine) }
        switch WorkPlan(workspace: item.workspace, agent: work.agent, prompt: reusesWorkspace ? nil : prompt) {
        case .create:
            let name = WorkRef(item: item, viewer: engine.github?.viewer, ticketRepo: engine.settings.ticketRepo)?.branch ?? "a new worktree"
            return "Creates the worktree \(name) in Orca and starts \(work.agent) with “\(prompt)”."
        case .open where reusesWorkspace:
            return "Opens \(place ?? "the workspace") in Orca without a new prompt."
        case .open:
            return "Opens \(place ?? "the workspace") in Orca. Its agent is still busy, so no prompt is sent."
        case .send:
            return "Sends “\(prompt)” to the \(work.agent) session in \(place ?? "the workspace"), keeping its context."
        case .newTerminal:
            return "Starts \(work.agent) with “\(prompt)” in \(place ?? "the workspace")."
        case .nothing:
            return ""
        }
    }

    /// Loop has no way to be driven from outside, so Start work copies the prompt and brings Loop forward.
    private static func loopHelp(_ item: WorkItem, prompt: String, reusesWorkspace: Bool, place: String?, engine: InboxEngine) -> String {
        let thread = item.workspace?.mainAgent?.lastAssistantMessage.map { "“\($0)”" } ?? "its thread"
        guard let workspace = item.workspace else {
            let name = WorkRef(item: item, viewer: engine.github?.viewer, ticketRepo: engine.settings.ticketRepo)?.branch ?? "a new worktree"
            return "Copies “\(prompt)” with the branch \(name) and brings n8n Loop forward. Paste it into a new thread there."
        }
        if reusesWorkspace { return "Brings n8n Loop forward. Open \(thread) in \(place ?? "the workspace")." }
        if workspace.agents.contains(where: { $0.state != "idle" && $0.state != "done" }) {
            return "Brings n8n Loop forward. Its thread is still busy, so no prompt is copied."
        }
        return "Copies “\(prompt)” and brings n8n Loop forward. Paste it into \(thread) in \(place ?? "the workspace")."
    }

    static func openTitle(_ harness: HarnessKind) -> String { "Open in \(harness.title)" }

    static func openWorkspace(_ workspace: Workspace, engine: InboxEngine) {
        Task {
            await engine.open(workspace)
            if engine.actionError == nil { activateHarness(engine.settings.harness) }
        }
    }

    /// Orca's CLI switches tabs but leaves another app in front, and Loop can only be brought forward.
    static func activateHarness(_ harness: HarnessKind) {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: harness.bundleID).first {
            app.activate()
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: harness.bundleID) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    static func openInBrowser(_ item: WorkItem) {
        if let url = item.url.flatMap(URL.init(string:)) { NSWorkspace.shared.open(url) }
    }

    static func openInLinear(_ item: WorkItem) {
        if let url = item.linkedTicket.flatMap({ URL(string: $0.url) }) { NSWorkspace.shared.open(url) }
    }

    static func copyLink(_ item: WorkItem) {
        guard let url = item.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
    }
}
