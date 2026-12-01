//
//  ToolGate.swift
//  Clicky
//
//  M4 A4 — the named tool set an agent run may call, logged once per run
//  as the turn's approval line so the console shows exactly what the model
//  is allowed to call. (The opencode serve permission rulesets lived here
//  until that link was removed.)
//

import Foundation

enum ToolGate {

    /// M5 unified loop set — file/shell tools plus the UI tools that run
    /// through the CompanionManager main-actor handler.
    static let unifiedRunApprovedToolNames: [String] = [
        "bash", "read", "write", "edit", "osascript", "screenshot", "ui", "wait"
    ]

    /// Approval record printed at run start (Claude key present, C2).
    static var unifiedTurnApprovalLogLine: String {
        "🛡 ToolGate: approved for this turn (unified): " + unifiedRunApprovedToolNames.joined(separator: ", ")
    }
}
