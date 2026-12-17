import Foundation

public struct ModSmithTurn: Decodable, Identifiable {
    public let id: String
    public let role: String
    public let text: String
    public var status: String?
    public var notes: String?
    public var checks: [String]?
    public var pauseReason: String?
    enum CodingKeys: String, CodingKey {
        case id, role, text, status, notes, checks
        case pauseReason = "pause_reason"
    }
    public var pauseExplanation: String? {
        switch pauseReason {
        case "request_limit": return "Paused at this run’s request limit. Progress is saved for Resume."
        case "time_limit": return "Paused at this run’s time limit. Progress is saved for Resume."
        case "no_progress": return "Paused because the last attempts made no further progress. Work is saved for Resume."
        default: return nil
        }
    }
    public var displayText: String {
        text.replacingOccurrences(of: "NEEDS THE RESIDENT AGENT:", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    public var outcomeLabel: String? {
        guard role == "assistant" else { return nil }
        switch status {
        case "active": return "Completed and checked"
        case "partial": return "Not finished"
        case "needs_help": return "Action needed"
        case "failed": return "Couldn’t complete"
        case "interrupted": return "Stopped"
        case "ready": return "Not checked yet"
        default: return nil
        }
    }
    public var reportedChecks: [String] {
        (checks ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}

public struct ModSmithChoice: Decodable, Identifiable {
    public let id: String
    public let label: String
    public let description: String
}

public struct ModSmithNextStep: Decodable {
    public let title: String
    public let detail: String
    public let action: String
    public let options: [ModSmithChoice]?
}

public struct ModSmithUsage: Decodable {
    public let entryPoint: String
    public let steps: [String]
    public let tips: String
    enum CodingKeys: String, CodingKey { case entryPoint = "entry_point", steps, tips }
}

public struct TaskArtifact: Decodable, Identifiable {
    public let name: String
    public let path: String
    public let bytes: Int
    public var id: String { path }
}

public struct ModSmithProject: Decodable, Identifiable {
    public let id: String
    public let name: String
    public let kind: String?
    public let ask_request: String?
    public let target_webview: UInt64?
    public let artifacts: [TaskArtifact]?
    public var isTask: Bool { kind == "task" }
    public let scope: String
    public let url: String
    public let status: String
    public let summary: String
    public let turns: [ModSmithTurn]
    public let files: [String]
    public let favicon: String?
    public let enabled: Bool
    public let canUndo: Bool
    public let undoLabel: String?
    public let nextStep: ModSmithNextStep?
    public let repairNotice: String?
    public let usage: ModSmithUsage?
    enum CodingKeys: String, CodingKey {
        case id, name, kind, ask_request, target_webview, artifacts, scope, url, status, summary, turns, files, enabled, favicon, usage
        case canUndo = "can_undo", undoLabel = "undo_label"
        case nextStep = "next_step", repairNotice = "repair_notice"
    }
    public var scopeLabel: String {
        if isTask { return "Run once · " + (URL(string: url)?.host ?? "This page") }
        switch scope {
        case "browser": return "Across Bowser"
        case "app": return "Only this app"
        default: return "\(URL(string: url)?.host ?? url) · includes subdomains"
        }
    }
    public var canContinue: Bool {
        ["partial", "needs_help", "failed", "interrupted"].contains(status)
    }
    public var canRetry: Bool {
        files.isEmpty && ["failed", "interrupted"].contains(status) && nextStep == nil
    }
    public var recoveryLabel: String { isTask ? "Resume task" : canRetry ? "Try again" : "Resume testing & fixes" }
    public var recoveryAction: String { canRetry ? "retry" : "continue" }
    public var canEnableAndTest: Bool {
        status != "working" && !enabled && !files.isEmpty
    }
    public var needsNextStep: Bool {
        nextStep?.options != nil || (status == "needs_help" && !canEnableAndTest) || (canContinue && nextStep != nil)
    }
    public var statusLabel: String {
        switch status {
        case "working": return isTask ? "Working…" : "Building…"
        case "partial": return "Unfinished"
        case "failed": return "Needs attention"
        case "needs_help": return "Needs your input"
        case "interrupted": return "Interrupted"
        case "restored": return files.isEmpty ? "Removed" : "Restored"
        case "ready": return files.isEmpty ? "Draft" : "Not yet verified"
        case "active": return isTask ? "Completed" : files.isEmpty ? "Draft" : "Ready"
        default: return files.isEmpty ? "Draft" : "Not yet verified"
        }
    }
}

public struct ModSmithExisting: Decodable, Identifiable {
    public let path: String
    public let name: String
    public let scope: String
    public let favicon: String?
    public let enabled: Bool
    public var id: String { path }
}

public struct ModSmithProfile: Decodable {
    public let id: String
    public let name: String
    public let icon: String?
    public let character: String?
}

public struct ModSmithSnapshot: Decodable {
    public init() {}
    public var workspace_profile: ModSmithProfile?
    public var running_profile: ModSmithProfile?
    public var available_mods: [ModSmithExisting]? = nil
    public var projects: [ModSmithProject] = []
    public var selected: String?
    public var busy = false
    public var running_run: String?
    public var running_project: String?
    public var accepted: String?
    public var error: String?
    public var notice: String?
    public var progress: [String] = []
    public var stage = "Inspecting page"
    public var unrepresentedMods: [ModSmithExisting] {
        func canonical(_ path: String) -> String { path.hasSuffix(".off") ? String(path.dropLast(4)) : path }
        let owned = Set(projects.flatMap { $0.files }.map(canonical))
        return (available_mods ?? []).filter { !owned.contains(canonical($0.path)) }
    }
    public var canStop: Bool { busy && (running_run != nil || projects.contains(where: { $0.status == "working" })) }
}

@MainActor public protocol ModSmithPresentation: AnyObject {
    var workspacePage: String { get set }
    var instructionsOpen: Bool { get set }
    var isSiteApp: Bool { get }
    var snapshot: ModSmithSnapshot { get }
    var draft: String { get set }
    var scope: String { get set }
    var scopeChoice: ModScopeChoice { get }
    var connectionError: String? { get }
    var targetURL: String { get }
    var project: ModSmithProject? { get }
    func action(_ action: String, project: String?, path: String?)
    func submit()
}
public extension ModSmithPresentation {
    var requestKind: String { project?.kind ?? (project == nil ? scopeChoice.kind : "mod") }
    func action(_ action: String, project: String? = nil, path: String? = nil) {
        self.action(action, project: project, path: path)
    }
}
