//
//  HomePages.swift
//  Clicky
//
//  The four Home pages: Clickys (companion overview), Suggestions (locked
//  proactive rules as toggles), Skills (user skill manager), and Settings.
//  Copy is original; the rule set matches the locked M3 suggestion rules.
//

import AppKit
import ServiceManagement
import SwiftUI

// MARK: - Shared bits

/// A titled flat card (UI2) — the standard page building block.
struct HomeCard<Content: View>: View {
    var title: String? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(HomeTheme.textTertiary)
                    .textCase(.uppercase)
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(HomeTheme.card)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(HomeTheme.cardStroke, lineWidth: 1)
                )
        )
    }
}

private var todayString: String {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter.string(from: Date())
}

// MARK: - Clickys Page

struct HomeCompanionsPage: View {
    @ObservedObject var companionManager: CompanionManager

    private var voiceEngineLine: String {
        let lockedDate = UserDefaults.standard.string(forKey: "clickyTTSQuotaExhaustedDate")
        if lockedDate == todayString {
            return "System voice (ElevenLabs resets daily)"
        }
        return "ElevenLabs (free tier)"
    }

    private var statusChipText: String {
        switch companionManager.notchPillStatus {
        case .idle: return "Ready"
        case .listening: return "Listening"
        case .working: return "Working"
        }
    }

    private var statusChipColor: Color {
        switch companionManager.notchPillStatus {
        case .idle: return DS.Colors.overlayCursorBlue
        case .listening: return DS.Colors.success
        case .working: return DS.Colors.warning
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HomePageTitle(systemImage: "person.2.fill", title: "Companions", subtitle: "Who you're talking to")

                // Hero card — the live companion (named by its persona).
                HStack(spacing: 16) {
                    ZStack {
                        Circle()
                            // The eyes sit on the notch's near-black in both
                            // light and dark mode.
                            .fill(ClickyTheme.notchBlack)
                            .overlay(
                                Circle().stroke(
                                    Color(hex: companionManager.activePersona.accentHex).opacity(0.75),
                                    lineWidth: 2
                                )
                            )
                            .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                        NotchEyesPairView()
                    }
                    .frame(width: 72, height: 72)

                    VStack(alignment: .leading, spacing: 5) {
                        Text(companionManager.activePersona.name)
                            .font(.system(size: 18, weight: .bold))
                            .foregroundColor(HomeTheme.textPrimary)
                        Text(companionManager.activePersona.quip)
                            .font(.system(size: 13))
                            .foregroundColor(HomeTheme.textSecondary)
                        // M7.1 — Pip's tier lock is a behavior change; say it
                        // out loud on the card so Smart-vs-fast is never a
                        // mystery ("why did Pip answer like the fast model?").
                        if companionManager.activePersona.id == LazyPersona.pipID {
                            Text("runs fast by design")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(HomeTheme.textSecondary.opacity(0.8))
                        }
                        HStack(spacing: 6) {
                            Circle()
                                .fill(statusChipColor)
                                .frame(width: 6, height: 6)
                            Text(statusChipText)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(statusChipColor)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(statusChipColor.opacity(0.12))
                                .overlay(Capsule().stroke(statusChipColor.opacity(0.35), lineWidth: 1))
                        )
                    }

                    Spacer()

                    Text("Hold Control + Option to talk.")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(HomeTheme.textTertiary)
                        .padding(.trailing, 4)
                }
                .padding(18)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(HomeTheme.fill(0.05))
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .stroke(HomeTheme.fill(0.08), lineWidth: 1)
                        )
                )

                // Quick stats.
                HStack(spacing: 12) {
                    HomeStatCard(
                        label: "Model",
                        value: companionManager.selectedModel == "smart"
                            ? "Smart"
                            : companionManager.selectedModel == "auto" ? "Auto" : "Fast"
                    )
                    HomeStatCard(label: "Brain", value: "Free chain")
                    HomeStatCard(label: "Voice", value: voiceEngineLine)
                }

                // Personas — the Clickys you can switch between. Selection
                // changes the prompt addendum (how Clicky speaks) and the hero.
                Text("Switch companion")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(HomeTheme.textTertiary)
                    .textCase(.uppercase)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 12)], spacing: 12) {
                    ForEach(LazyPersona.builtIns) { persona in
                        Button {
                            companionManager.setActivePersona(id: persona.id)
                        } label: {
                            HStack(spacing: 10) {
                                personaDisc(persona)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(persona.name)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundColor(HomeTheme.textPrimary)
                                    Text(persona.quip)
                                        .font(.system(size: 11))
                                        .foregroundColor(HomeTheme.textTertiary)
                                        .lineLimit(2)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(
                                        isPersonaActive(persona)
                                            ? personaAccent(persona).opacity(0.08)
                                            : HomeTheme.fill(0.04)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .stroke(
                                                isPersonaActive(persona)
                                                    ? personaAccent(persona).opacity(0.45)
                                                    : HomeTheme.fill(0.06),
                                                lineWidth: 1
                                            )
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .pointerCursor()
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func isPersonaActive(_ persona: LazyPersona) -> Bool {
        persona.id == companionManager.activePersonaID
    }

    private func personaAccent(_ persona: LazyPersona) -> Color {
        Color(hex: persona.accentHex)
    }

    private func personaDisc(_ persona: LazyPersona) -> some View {
        let accent = personaAccent(persona)
        let active = isPersonaActive(persona)
        return ZStack {
            Circle().fill(accent.opacity(0.20))
            Text(persona.initial)
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(accent)
        }
        .frame(width: 36, height: 36)
        .overlay(
            Circle().stroke(
                active ? accent : HomeTheme.fill(0.10),
                lineWidth: active ? 2 : 1
            )
        )
    }
}

private struct HomeStatCard: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(HomeTheme.textTertiary)
            Text(value)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(HomeTheme.textPrimary)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(HomeTheme.fill(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(HomeTheme.fill(0.06), lineWidth: 1)
                )
        )
    }
}

// MARK: - Suggestions Page

struct HomeSuggestionsPage: View {
    /// Observed directly so cards, pause state, and sensing status update live.
    @ObservedObject var engine: ProactiveSuggestionEngine

    /// Locked M3 rule set — toggles persist here so the sensing reads them.
    @AppStorage("clickySuggestionRule_breaks") private var ruleBreaks = true
    @AppStorage("clickySuggestionRule_routines") private var ruleRoutines = true
    @AppStorage("clickySuggestionRule_daily") private var ruleDaily = true
    @AppStorage("clickySuggestionRule_dnd") private var ruleDnd = true

    @State private var newRoutineName = ""
    @State private var newRoutineInterval: Double = 24
    @State private var newRoutineDueNow = false

    private static let cadenceOptions: [(hours: Double, label: String)] = [
        (1, "Hourly"),
        (6, "Every 6h"),
        (12, "Every 12h"),
        (24, "Daily"),
        (72, "Every 3 days"),
        (168, "Weekly")
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HomePageTitle(systemImage: "lightbulb.fill", title: "Suggestions", subtitle: "Things Clicky can take off your plate")

                // Sensing status — one quiet line proving the probes are live.
                Text(sensingStatusLine)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(HomeTheme.textTertiary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(HomeTheme.fill(0.05)))

                // Pause banner — "ignore breaks until 3pm" landed here.
                if let pausedUntil = engine.pauseUntil, pausedUntil > Date() {
                    HStack(spacing: 10) {
                        Image(systemName: "moon.fill")
                            .font(.system(size: 12))
                            .foregroundColor(DS.Colors.warning)
                        Text("Paused until \(pausedUntil.formatted(date: .omitted, time: .shortened))")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(HomeTheme.textPrimary)
                        Spacer()
                        Button("Resume now") {
                            engine.resumeSuggestions()
                        }
                        .buttonStyle(GelButtonStyle(accentTint: true))
                    }
                    .padding(14)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(DS.Colors.warning.opacity(0.06))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(DS.Colors.warning.opacity(0.28), lineWidth: 1)
                            )
                    )
                }

                // Cards — routine cards can be settled in place; any card
                // can be dismissed.
                if engine.suggestions.isEmpty {
                    HomeCard {
                        Text("No suggestions right now.")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(HomeTheme.textSecondary)
                        Text("One batch a day after 6 am while you're at your Mac: overdue routines, a take-five after a long stretch, yesterday's most-used app — never while Focus is on. Say “ignore breaks until 3pm” to go quiet on demand.")
                            .font(.system(size: 12))
                            .foregroundColor(HomeTheme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    VStack(spacing: 10) {
                        ForEach(engine.suggestions) { card in
                            suggestionCard(card)
                        }
                    }
                }

                // Routines — the raw material for routine cards.
                Text("Routines")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(HomeTheme.textTertiary)
                    .textCase(.uppercase)

                if engine.routines.isEmpty {
                    HomeCard {
                        Text("No routines yet — add one below and its overdue nudge joins the daily batch.")
                            .font(.system(size: 12))
                            .foregroundColor(HomeTheme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    VStack(spacing: 10) {
                        ForEach(engine.routines) { routine in
                            routineRow(routine)
                        }
                    }
                }

                HomeCard(title: "Add a routine") {
                    VStack(alignment: .leading, spacing: 10) {
                        TextField("Name — e.g. Water the plants", text: $newRoutineName)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .foregroundColor(HomeTheme.textPrimary)
                            .padding(10)
                            .background(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(HomeTheme.inset)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .stroke(HomeTheme.fill(0.08), lineWidth: 1)
                                    )
                            )

                        HStack(spacing: 12) {
                            Picker("", selection: $newRoutineInterval) {
                                ForEach(Self.cadenceOptions, id: \.hours) { option in
                                    Text(option.label).tag(option.hours)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .frame(width: 140)

                            Toggle("", isOn: $newRoutineDueNow)
                                .labelsHidden()
                                .toggleStyle(.gel)
                            Text("Due right now")
                                .font(.system(size: 12))
                                .foregroundColor(HomeTheme.textSecondary)

                            Spacer(minLength: 0)
                        }

                        Button("Add routine") {
                            engine.addRoutine(
                                name: newRoutineName,
                                intervalHours: newRoutineInterval,
                                dueNow: newRoutineDueNow
                            )
                            newRoutineName = ""
                            newRoutineDueNow = false
                        }
                        .buttonStyle(GelButtonStyle(accentTint: true))
                        .disabled(newRoutineName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }

                Text("Rules")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(HomeTheme.textTertiary)
                    .textCase(.uppercase)

                VStack(spacing: 10) {
                    HomeRuleRow(
                        title: "Take-five break cards",
                        caption: "One calm card after a 50-minute stretch — never a nag loop.",
                        isOn: $ruleBreaks
                    )
                    HomeRuleRow(
                        title: "Settle overdue routines",
                        caption: "A routine past due gets one calm nudge — not a nag loop.",
                        isOn: $ruleRoutines
                    )
                    HomeRuleRow(
                        title: "One nudge a day, after 6 am",
                        caption: "At most one proactive suggestion a day, only once you're at your Mac.",
                        isOn: $ruleDaily
                    )
                    HomeRuleRow(
                        title: "Respect Do Not Disturb",
                        caption: "When Focus is on, everything waits quietly.",
                        isOn: $ruleDnd
                    )
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear {
            // Visiting the page counts as reading — clear the badge.
            engine.markAllRead()
        }
    }

    // MARK: - Pieces

    private var sensingStatusLine: String {
        let focus = engine.isDoNotDisturbActive ? "Focus on" : "Focus off"
        let idle = engine.secondsSinceLastInput
        let input: String
        if idle < 5 {
            input = "you're active"
        } else if idle < 3600 {
            input = "input \(Int(idle))s ago"
        } else {
            input = "input \(Int(idle / 60))m ago"
        }
        let batch = engine.lastDeliveredDay == ProactiveSuggestionEngine.dayString(Date())
            ? "batch sent today"
            : "batch waiting"
        return "\(focus) · \(input) · \(batch)"
    }

    private func suggestionCard(_ card: LazySuggestion) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon(for: card.kind))
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(DS.Colors.overlayCursorBlue)
                .frame(width: 20)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                Text(card.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(HomeTheme.textPrimary)
                Text(card.body)
                    .font(.system(size: 12))
                    .foregroundColor(HomeTheme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            if let routineID = card.routineID {
                Button("Done") {
                    engine.completeRoutine(id: routineID)
                }
                .buttonStyle(GelButtonStyle(accentTint: true))
            }

            Button {
                engine.dismiss(id: card.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(HomeTheme.textTertiary)
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(HomeTheme.fill(0.05))
                    )
            }
            .buttonStyle(.plain)
            .pointerCursor()
            .help("Dismiss")
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(HomeTheme.fill(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(HomeTheme.fill(0.06), lineWidth: 1)
                )
        )
    }

    private func icon(for kind: LazySuggestion.Kind) -> String {
        switch kind {
        case .routine: return "arrow.clockwise"
        case .usage: return "clock"
        case .note: return "lightbulb"
        }
    }

    private func routineRow(_ routine: LazyRoutine) -> some View {
        let overdue = routine.isOverdue()
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(routine.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(HomeTheme.textPrimary)
                Text(routineStatusText(routine))
                    .font(.system(size: 12))
                    .foregroundColor(overdue ? DS.Colors.warning : HomeTheme.textTertiary)
            }
            Spacer()
            Button {
                engine.removeRoutine(id: routine.id)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(HomeTheme.textTertiary)
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(HomeTheme.fill(0.05))
                    )
            }
            .buttonStyle(.plain)
            .pointerCursor()
            .help("Remove routine")
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(HomeTheme.fill(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(HomeTheme.fill(0.06), lineWidth: 1)
                )
        )
    }

    private func routineStatusText(_ routine: LazyRoutine) -> String {
        let cadence = Self.cadenceLabel(hours: routine.intervalHours)
        if routine.isOverdue() {
            return "\(cadence) · was due \(routine.overdueLabel())"
        }
        let relative = RelativeDateTimeFormatter()
            .localizedString(for: routine.nextDueDate(), relativeTo: Date())
        return "\(cadence) · due \(relative)"
    }

    private static func cadenceLabel(hours: Double) -> String {
        cadenceOptions.first { $0.hours == hours }?.label ?? "every \(Int(hours))h"
    }
}

private struct HomeRuleRow: View {
    let title: String
    let caption: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(HomeTheme.textPrimary)
                Text(caption)
                    .font(.system(size: 12))
                    .foregroundColor(HomeTheme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.gel)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(HomeTheme.fill(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(HomeTheme.fill(0.06), lineWidth: 1)
                )
        )
    }
}

// MARK: - Skills Page

struct HomeSkillsPage: View {
    @ObservedObject var companionManager: CompanionManager

    @State private var newSkillName = ""
    @State private var newSkillPrompt = ""
    @State private var addErrorText: String?
    @State private var expandedBundledSkillName: String?
    // M12 — install flow. Scan and install are deliberately two steps: a
    // scan makes two keyless API calls and writes NOTHING, so the user sees
    // what a repo contains before 60 raw files are fetched.
    @State private var installSource = ""
    @State private var scanResult: ImportedSkills.RepositoryScan?
    @State private var installStatusText: String?
    @State private var installErrorText: String?
    @State private var isScanning = false
    @State private var isInstalling = false
    @State private var expandedInstalledSkillName: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HomePageTitle(systemImage: "puzzlepiece.extension.fill", title: "Skills", subtitle: "What Clicky knows how to do")

                Text("Skills are instructions I always follow — paste-as-plain-text, always-confirm-before-send, that sort of thing.")
                    .font(.system(size: 12))
                    .foregroundColor(HomeTheme.textTertiary)

                // B2: bundled MIT skills — tap a row to read the full skill.
                HomeCard(title: "Bundled skills · \(BundledSkills.all.count)") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(BundledSkills.all) { entry in
                            let isExpanded = expandedBundledSkillName == entry.name
                            Button {
                                withAnimation(.easeInOut(duration: 0.15)) {
                                    expandedBundledSkillName = isExpanded ? nil : entry.name
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 8) {
                                        Text(entry.name)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundColor(HomeTheme.textPrimary)
                                        Spacer()
                                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundColor(HomeTheme.textTertiary)
                                    }
                                    Text(entry.description)
                                        .font(.system(size: 12))
                                        .foregroundColor(HomeTheme.textTertiary)
                                        .lineLimit(isExpanded ? nil : 2)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .multilineTextAlignment(.leading)
                                    if isExpanded {
                                        Text(entry.body)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundColor(HomeTheme.textSecondary)
                                            .lineLimit(nil)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .multilineTextAlignment(.leading)
                                            .padding(10)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .background(
                                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                    .fill(HomeTheme.inset)
                                            )
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .pointerCursor()
                            .padding(.vertical, 4)
                        }
                    }
                }

                // M12 — install Agent Skills (agentskills.io SKILL.md) from
                // any public GitHub repo. Keyless: no third credential.
                HomeCard(title: "Install from GitHub") {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Add skills from any public repo that ships SKILL.md files — owner/repo or a github.com URL. Free, no account, up to \(ImportedSkills.maximumSkillCount) installed.")
                            .font(.system(size: 12))
                            .foregroundColor(HomeTheme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)

                        TextField("owner/repo — e.g. nousresearch/hermes-agent", text: $installSource)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .foregroundColor(HomeTheme.textPrimary)
                            .padding(10)
                            .background(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(HomeTheme.inset)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .stroke(HomeTheme.fill(0.08), lineWidth: 1)
                                    )
                            )

                        if let scanResult {
                            Text("\(scanResult.skillPaths.count) SKILL.md file(s) in \(scanResult.sourceLabel) · \(scanResult.branch)\(scanResult.wasTruncated ? " · list capped at \(ImportedSkills.maximumScannedSkillPathCount)" : "")\(scanResult.repositoryLicense.map { " · \($0)" } ?? "")")
                                .font(.system(size: 12))
                                .foregroundColor(HomeTheme.textTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if let installStatusText {
                            Text(installStatusText)
                                .font(.system(size: 12))
                                .foregroundColor(HomeTheme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let installErrorText {
                            Text(installErrorText)
                                .font(.system(size: 12))
                                .foregroundColor(DS.Colors.warningText)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        HStack(spacing: 10) {
                            Button {
                                scanRepository()
                            } label: {
                                Text(isScanning ? "Scanning…" : "Scan")
                            }
                            .buttonStyle(GelButtonStyle(accentTint: true))
                            .disabled(
                                installSource.trimmingCharacters(in: .whitespaces).isEmpty
                                    || isScanning
                                    || isInstalling
                            )

                            if let scanResult {
                                Button {
                                    installScanned()
                                } label: {
                                    Text(isInstalling ? "Installing…" : "Install \(min(scanResult.skillPaths.count, ImportedSkills.maximumSkillCount)) skills")
                                }
                                .buttonStyle(GelButtonStyle(accentTint: true))
                                .disabled(isScanning || isInstalling)
                            }
                        }
                    }
                }

                // M12 — what has actually been installed from GitHub.
                if !companionManager.importedSkills.isEmpty {
                    HomeCard(title: "Installed skills · \(companionManager.importedSkills.count)") {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(companionManager.importedSkills) { record in
                                let isExpanded = expandedInstalledSkillName == record.name
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 8) {
                                        Text(record.name)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundColor(HomeTheme.textPrimary)
                                        if let license = record.license, !license.isEmpty {
                                            Text(license)
                                                .font(.system(size: 10, weight: .medium))
                                                .foregroundColor(HomeTheme.textTertiary)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Capsule().fill(HomeTheme.fill(0.06)))
                                        }
                                        Spacer()
                                        Button {
                                            resync(record)
                                        } label: {
                                            Image(systemName: "arrow.triangle.2.circlepath")
                                                .font(.system(size: 11, weight: .medium))
                                                .foregroundColor(HomeTheme.textTertiary)
                                                .frame(width: 26, height: 26)
                                                .background(
                                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                        .fill(HomeTheme.fill(0.05))
                                                )
                                        }
                                        .buttonStyle(.plain)
                                        .pointerCursor()
                                        .help("Re-sync from \(record.source)")
                                        Button {
                                            companionManager.removeImportedSkill(id: record.id)
                                            if expandedInstalledSkillName == record.name {
                                                expandedInstalledSkillName = nil
                                            }
                                        } label: {
                                            Image(systemName: "trash")
                                                .font(.system(size: 11, weight: .medium))
                                                .foregroundColor(HomeTheme.textTertiary)
                                                .frame(width: 26, height: 26)
                                                .background(
                                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                        .fill(HomeTheme.fill(0.05))
                                                )
                                        }
                                        .buttonStyle(.plain)
                                        .pointerCursor()
                                        .help("Remove skill")
                                    }
                                    Button {
                                        withAnimation(.easeInOut(duration: 0.15)) {
                                            expandedInstalledSkillName = isExpanded ? nil : record.name
                                        }
                                    } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(record.summary)
                                                .font(.system(size: 12))
                                                .foregroundColor(HomeTheme.textTertiary)
                                                .lineLimit(isExpanded ? nil : 2)
                                                .fixedSize(horizontal: false, vertical: true)
                                                .multilineTextAlignment(.leading)
                                            if isExpanded {
                                                Text(record.body)
                                                    .font(.system(size: 11, design: .monospaced))
                                                    .foregroundColor(HomeTheme.textSecondary)
                                                    .lineLimit(nil)
                                                    .fixedSize(horizontal: false, vertical: true)
                                                    .multilineTextAlignment(.leading)
                                                    .padding(10)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                    .background(
                                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                            .fill(HomeTheme.inset)
                                                    )
                                                Text("\(record.source) · \(record.sourcePath) · imported \(record.importedAt.formatted(date: .abbreviated, time: .omitted))")
                                                    .font(.system(size: 10))
                                                    .foregroundColor(HomeTheme.textTertiary)
                                                    .fixedSize(horizontal: false, vertical: true)
                                            }
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .pointerCursor()
                                }
                                .padding(14)
                                .background(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(HomeTheme.fill(0.04))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                .stroke(HomeTheme.fill(0.06), lineWidth: 1)
                                        )
                                )
                            }
                        }
                    }
                }

                // Existing skills.
                if companionManager.userSkills.isEmpty {
                    HomeCard {
                        Text("No skills yet.")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(HomeTheme.textSecondary)
                    }
                } else {
                    VStack(spacing: 10) {
                        ForEach(companionManager.userSkills) { skill in
                            HStack(alignment: .top, spacing: 12) {
                                GelCheckmark(size: 18)
                                    .padding(.top, 1)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(skill.name)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundColor(HomeTheme.textPrimary)
                                    Text(skill.promptText)
                                        .font(.system(size: 12))
                                        .foregroundColor(HomeTheme.textTertiary)
                                        .lineLimit(2)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer()
                                Button {
                                    companionManager.removeUserSkill(id: skill.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundColor(HomeTheme.textTertiary)
                                        .frame(width: 26, height: 26)
                                        .background(
                                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                .fill(HomeTheme.fill(0.05))
                                        )
                                }
                                .buttonStyle(.plain)
                                .pointerCursor()
                                .help("Remove skill")
                            }
                            .padding(14)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(HomeTheme.fill(0.04))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .stroke(HomeTheme.fill(0.06), lineWidth: 1)
                                    )
                            )
                        }
                    }
                }

                // Add a skill.
                HomeCard(title: "Add a skill") {
                    VStack(alignment: .leading, spacing: 10) {
                        TextField("Name — e.g. Plain-text paste", text: $newSkillName)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .foregroundColor(HomeTheme.textPrimary)
                            .padding(10)
                            .background(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(HomeTheme.inset)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .stroke(HomeTheme.fill(0.08), lineWidth: 1)
                                    )
                            )

                        TextField("Instruction — e.g. Always paste clipboard text without formatting.", text: $newSkillPrompt)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .foregroundColor(HomeTheme.textPrimary)
                            .padding(10)
                            .background(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(HomeTheme.inset)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .stroke(HomeTheme.fill(0.08), lineWidth: 1)
                                    )
                            )

                        if let addErrorText {
                            Text(addErrorText)
                                .font(.system(size: 12))
                                .foregroundColor(DS.Colors.warningText)
                        }

                        Button {
                            addSkill()
                        } label: {
                            Text("Add skill")
                        }
                        .buttonStyle(GelButtonStyle(accentTint: true))
                        .disabled(newSkillName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }

                // M12 — bench (local edition): what the catalog costs every
                // turn, and which installed skills never earn their bytes.
                // Numbers only — judging whether a skill made an answer
                // BETTER needs a model call, which is what M13/M14 exist to
                // spend properly.
                let benchReport = SkillBench.report(
                    catalogBlock: companionManager.skillCatalogBlock,
                    installedNames: companionManager.importedSkills.map(\.name)
                )
                HomeCard(title: "Bench") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Catalog · \(benchReport.bundledCount) bundled + \(benchReport.installedCount) installed = \(benchReport.catalogUTF8Bytes) bytes ≈ \(benchReport.estimatedCatalogTokens) tokens on every turn")
                            .font(.system(size: 12))
                            .foregroundColor(HomeTheme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)

                        Text(benchReport.matchedSkillNames.isEmpty
                             ? "No skill body has been injected yet — ask me something a skill covers."
                             : "\(benchReport.matchedSkillNames.count) skill(s) injected so far\(benchReport.neverMatchedInstalledCount > 0 ? " · \(benchReport.neverMatchedInstalledCount) installed skill(s) have never matched — they still cost catalog bytes every turn" : "")")
                            .font(.system(size: 12))
                            .foregroundColor(HomeTheme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)

                        if !benchReport.matchedSkillNames.isEmpty {
                            Text(benchReport.matchedSkillNames.prefix(8).joined(separator: " · "))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(HomeTheme.textTertiary)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Button {
                            SkillBench.resetCounts()
                        } label: {
                            Text("Reset counts")
                        }
                        .buttonStyle(GelButtonStyle(accentTint: true))
                    }
                }

                // MIT attribution (rule 7) — mirrors NOTICE.md at the repo root.
                Text("Bundled skills © Nous Research (hermes-agent, MIT) · blender-toolkit via dev-gom marketplace (MIT)")
                    .font(.system(size: 10))
                    .foregroundColor(HomeTheme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func scanRepository() {
        let source = installSource
        installErrorText = nil
        installStatusText = nil
        scanResult = nil
        isScanning = true
        Task {
            do {
                scanResult = try await companionManager.scanSkillRepository(source)
            } catch let failure as ImportedSkills.Failure {
                installErrorText = failure.message
            } catch {
                installErrorText = error.localizedDescription
            }
            isScanning = false
        }
    }

    private func installScanned() {
        guard let scan = scanResult else { return }
        installErrorText = nil
        installStatusText = nil
        isInstalling = true
        Task {
            let outcome = await companionManager.installScannedSkills(scan)
            isInstalling = false
            if outcome.newCount == 0, outcome.updatedCount == 0 {
                installErrorText = "Nothing installed — \(outcome.rejectedCount) rejected, \(outcome.bundledCollisions) already bundled."
            } else {
                // Every branch of the outcome is named: a partially
                // successful install that hides its rejections is how a
                // feature starts quietly lying about what it did.
                var statusLine = "Installed \(outcome.newCount) new · updated \(outcome.updatedCount) · \(companionManager.importedSkills.count)/\(ImportedSkills.maximumSkillCount) total"
                if outcome.rejectedCount > 0 {
                    statusLine += " · \(outcome.rejectedCount) rejected"
                }
                if outcome.bundledCollisions > 0 {
                    statusLine += " · \(outcome.bundledCollisions) already bundled"
                }
                installStatusText = statusLine + "."
                scanResult = nil
            }
        }
    }

    private func resync(_ record: ImportedSkills.Record) {
        installErrorText = nil
        installStatusText = nil
        isInstalling = true
        Task {
            let didResync = await companionManager.resyncImportedSkill(id: record.id)
            isInstalling = false
            if didResync {
                installStatusText = "Re-synced \(record.name) from \(record.source)."
            } else {
                installErrorText = "Couldn't re-sync \(record.name) — check the network."
            }
        }
    }

    private func addSkill() {
        let name = newSkillName.trimmingCharacters(in: .whitespaces)
        let prompt = newSkillPrompt.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !prompt.isEmpty else {
            addErrorText = "Both a name and an instruction are needed."
            return
        }
        if companionManager.addUserSkill(named: name, promptText: prompt) {
            newSkillName = ""
            newSkillPrompt = ""
            addErrorText = nil
        } else {
            addErrorText = "Couldn't add that skill — a skill with the same name may already exist."
        }
    }
}

// MARK: - Settings Page

struct HomeSettingsPage: View {
    @ObservedObject var companionManager: CompanionManager
    @ObservedObject var mailManager: MailManager
    let onReplayTour: () -> Void

    @State private var launchAtLogin = false
    @AppStorage(TaskSuggestionsManager.enabledDefaultsKey) private var suggestAgentTasks = true
    @AppStorage(NotchChatManager.quickPeekDefaultsKey) private var quickPeekOnHover = true
    @State private var launchAtLoginError: String?
    @State private var outlookSetupExpanded = false
    // M9 — offline brain status: probed once when the page appears (a
    // localhost /api/tags round trip; instant connection-refused when the
    // Ollama server isn't running).
    @State private var offlineBrainStatusLine = "checking…"
    // M13 — efficiency report: read once when the Settings page appears
    // (traces.jsonl is trimmed to 300 lines on load, so this stays bounded).
    @State private var efficiencySummaries: [EfficiencyLedger.RouteSummary] = []

    private var voiceEngineLine: String {
        let lockedDate = UserDefaults.standard.string(forKey: "clickyTTSQuotaExhaustedDate")
        if lockedDate == todayString {
            return "System voice — ElevenLabs quota exhausted (retries daily)"
        }
        return "ElevenLabs (free tier)"
    }

    private var efficiencyFootnote: String {
        "Joules are estimated at ≈3 W per busy CPU-second — a documented assumption, "
            + "because measuring real power needs root and this app never asks for it. "
            + "CPU-s covers the whole Mac during the turn, so anything else running counts too. "
            + "Cloud energy is spent in Google's datacenter and cannot be measured from here — "
            + "the cloud-call count carries that axis instead. A ~ marks a tok/s figure "
            + "estimated from reply bytes rather than reported by the model. "
            + "The Cloudflare worker fallback is not instrumented yet."
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HomePageTitle(systemImage: "gearshape.fill", title: "Settings", subtitle: "How Clicky behaves on your Mac")

                HomeCard(title: "Model") {
                    Picker("Model", selection: Binding(
                        get: { companionManager.selectedModel },
                        set: { companionManager.setSelectedModel($0) }
                    )) {
                        Text("Fast").tag("fast")
                        Text("Smart").tag("smart")
                        Text("Auto").tag("auto")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    // labelsHidden() also hides the label from VoiceOver, so
                    // name the control back for screen readers — the card
                    // title is visual context, not an accessibility one.
                    .accessibilityLabel("Model")

                    // Auto is opt-in and nothing else changes: Fast and Smart
                    // are honoured exactly as set, and only Auto lets the
                    // router choose a tier per turn. Stated here because a
                    // segmented control that silently re-picks models would be
                    // the same silent swap M7.7 exists to prevent.
                    Text(
                        companionManager.selectedModel == "auto"
                            ? "Auto picks Fast or Smart per message from what worked before — "
                                + "short asks go fast, code and reasoning go smart, runs never downgrade. "
                                + "Fast and Smart are always used exactly as you set them."
                            : "Fast and Smart are used exactly as you set them. "
                                + "Choose Auto to let the learning loop pick per message."
                    )
                    .font(.system(size: 11))
                    .foregroundColor(HomeTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                HomeCard(title: "General") {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Launch at login")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(HomeTheme.textPrimary)
                            if let launchAtLoginError {
                                Text(launchAtLoginError)
                                    .font(.system(size: 11))
                                    .foregroundColor(DS.Colors.warningText)
                            }
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { launchAtLogin },
                            set: { setLaunchAtLogin($0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.gel)
                    }

                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Quick peek on notch hover")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(HomeTheme.textPrimary)
                            Text("Your chats and suggestions drop down while you hover")
                                .font(.system(size: 11))
                                .foregroundColor(HomeTheme.textSecondary)
                        }
                        Spacer()
                        Toggle("", isOn: $quickPeekOnHover)
                            .labelsHidden()
                            .toggleStyle(.gel)
                    }


                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Suggest agent tasks")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(HomeTheme.textPrimary)
                            Text("A few jobs each morning, hanging under the notch")
                                .font(.system(size: 11))
                                .foregroundColor(HomeTheme.textSecondary)
                        }
                        Spacer()
                        Toggle("", isOn: $suggestAgentTasks)
                            .labelsHidden()
                            .toggleStyle(.gel)
                    }

                    Divider()
                        .overlay(HomeTheme.fill(0.06))

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Voice engine")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(HomeTheme.textPrimary)
                        Text(voiceEngineLine)
                            .font(.system(size: 12))
                            .foregroundColor(HomeTheme.textSecondary)
                    }

                    Divider()
                        .overlay(HomeTheme.fill(0.06))

                    // M9 — the local brain that answers when the internet is
                    // down (or every cloud link failed). Local + free; model
                    // overridable via the clickyOllamaModel defaults key.
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Offline brain")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(HomeTheme.textPrimary)
                        Text(offlineBrainStatusLine)
                            .font(.system(size: 12))
                            .foregroundColor(HomeTheme.textSecondary)
                        // M9.1 — the brain was never the whole story: voice
                        // needs a TRANSCRIBER, and the cloud one cannot run
                        // offline. Say what actually happens instead of
                        // leaving the user pressing a key that does nothing.
                        Text("offline voice uses on-device Apple speech — if it can't hear you, I'll say so and you can type")
                            .font(.system(size: 11))
                            .foregroundColor(HomeTheme.textSecondary)
                            .opacity(0.85)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .task {
                        let configuredModel = UserDefaults.standard.string(
                            forKey: OllamaBrainTransport.modelDefaultsKey
                        ) ?? OllamaBrainTransport.defaultModelID
                        let reachable = await companionManager.ollamaBrainTransport.isReachable()
                        offlineBrainStatusLine = reachable
                            ? "\(configuredModel) · ready"
                            : "\(configuredModel) · not running"
                    }

                    Divider()
                        .overlay(HomeTheme.fill(0.06))

                    Button {
                        onReplayTour()
                    } label: {
                        Text("Replay the welcome tour")
                    }
                    .buttonStyle(GelButtonStyle())
                }

                // M15 — long-horizon memory: pick a folder, index it into a
                // local FTS5 store, and matching chunks ride along with the
                // next message (never before something matches).
                MemoryCard()

                // M13 — what each brain route actually cost: time to first
                // token, tokens, the CPU seconds this Mac spent, an estimated
                // joule figure, and how many cloud calls the turn made. The
                // footnote states the estimate's assumptions instead of
                // hiding them — the M7 truthfulness rule applies to numbers
                // too.
                HomeCard(title: "Efficiency") {
                    if efficiencySummaries.isEmpty {
                        Text("No turns recorded yet — ask me something and come back.")
                            .font(.system(size: 12))
                            .foregroundColor(HomeTheme.textSecondary)
                    } else {
                        ForEach(efficiencySummaries) { summary in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(summary.title)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(HomeTheme.textPrimary)
                                Text(summary.timingLine)
                                    .font(.system(size: 12))
                                    .foregroundColor(HomeTheme.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text(summary.costLine)
                                    .font(.system(size: 12))
                                    .foregroundColor(HomeTheme.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            if summary.id != efficiencySummaries.last?.id {
                                Divider()
                                    .overlay(HomeTheme.fill(0.06))
                            }
                        }

                        Text(efficiencyFootnote)
                            .font(.system(size: 11))
                            .foregroundColor(HomeTheme.textSecondary)
                            .opacity(0.85)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .task {
                    efficiencySummaries = EfficiencyLedger.report()
                }

                // M14 — the learning loop lives in its own view so a status
                // flip re-renders this card instead of the whole Settings page.
                LearningCard(companionManager: companionManager) {
                    efficiencySummaries = EfficiencyLedger.report()
                }

                HomeCard(title: "Permissions") {
                    HomePermissionRow(name: "Accessibility", granted: companionManager.hasAccessibilityPermission)
                    HomePermissionRow(name: "Screen Recording", granted: companionManager.hasScreenRecordingPermission)
                    HomePermissionRow(name: "Microphone", granted: companionManager.hasMicrophonePermission)
                    HomePermissionRow(name: "Screen Content", granted: companionManager.hasScreenContentPermission)
                }

                HomeCard(title: "Mail") {
                    mailAccountRow(.gmail)
                    Divider()
                        .overlay(HomeTheme.fill(0.06))
                    mailAccountRow(.outlook)
                }

                // C10 — the Mac's own apps, connected locally (no keys).
                ConnectorsCard(connectors: companionManager.localConnectors, google: companionManager.googleWorkspace)

                ChatsCard(companionManager: companionManager)

                if let lastError = companionManager.lastErrorText {
                    HomeCard(title: "Last issue") {
                        Text(lastError)
                            .font(.system(size: 12))
                            .foregroundColor(HomeTheme.textSecondary)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear {
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    private func setLaunchAtLogin(_ isEnabled: Bool) {
        do {
            if isEnabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = isEnabled
            launchAtLoginError = nil
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            launchAtLoginError = "Couldn't update login item: \(error.localizedDescription)"
        }
    }

    // MARK: - Mail (M6.1)

    private static let mailTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    @ViewBuilder
    private func mailAccountRow(_ provider: MailProvider) -> some View {
        let status = mailManager.status(for: provider)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(status.isConnected ? DS.Colors.success : HomeTheme.textTertiary.opacity(0.7))
                    .frame(width: 7, height: 7)
                Text(provider.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(HomeTheme.textPrimary)
                Spacer()
                if status.isConnected {
                    Button {
                        mailManager.syncNow(provider)
                    } label: {
                        Text("Sync now")
                    }
                    .buttonStyle(GelButtonStyle())
                    Button {
                        mailManager.disconnect(provider)
                    } label: {
                        Text("Disconnect")
                    }
                    .buttonStyle(GelButtonStyle())
                } else {
                    Button {
                        if provider == .outlook, MailOAuthClients.config(for: provider) == nil {
                            outlookSetupExpanded.toggle()
                        } else {
                            mailManager.connect(provider)
                        }
                    } label: {
                        Text(status.isConnecting ? "Waiting for browser…" : "Connect")
                    }
                    .buttonStyle(GelButtonStyle())
                    .disabled(status.isConnecting)
                }
            }
            Text(mailStatusLine(status))
                .font(.system(size: 12))
                .foregroundColor(HomeTheme.textSecondary)
            if let errorText = status.lastErrorText {
                Text(errorText)
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.warningText)
            }
            if provider == .outlook, outlookSetupExpanded, !status.isConnected {
                outlookSetupStepsCard
            }
        }
    }

    private func mailStatusLine(_ status: MailManager.ProviderStatus) -> String {
        guard status.isConnected else { return "Not connected" }
        var parts: [String] = []
        if !status.email.isEmpty { parts.append(status.email) }
        parts.append("\(status.messageCount) messages")
        if let lastSync = status.lastSyncAt {
            parts.append("synced \(Self.mailTimeFormatter.string(from: lastSync))")
        } else if status.isSyncing {
            parts.append("syncing…")
        }
        return parts.joined(separator: " · ")
    }

    /// Lazy's Azure steps, adapted (Clicky also asks for Mail.Send so M6.4
    /// can send approved drafts from Outlook too).
    private var outlookSetupStepsCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Outlook needs a one-time, free Azure app registration:")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(HomeTheme.textSecondary)
            Text("1. portal.azure.com → App registrations → New registration")
            Text("2. Accounts: any organizational directory + personal Microsoft accounts")
            Text("3. Redirect URI: platform Web → http://127.0.0.1")
            Text("4. API permissions → Microsoft Graph → delegated: Mail.Read, Mail.Send, offline_access")
            Text("5. Copy the Application (client) ID into mail-clients.json (outlook.clientId), then Connect")
        }
        .font(.system(size: 11))
        .foregroundColor(HomeTheme.textSecondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 2)
    }
}

// MARK: - Learning card (M14)

/// Settings → Learning: the router policy line, the judge, the spec-search
/// review and the approved guidance block. It owns its state — and its own
/// page-appear refresh — so a status flip re-renders this card instead of the
/// whole Settings page, while the policy refresh stays off the turn path where
/// learning must cost a chat nothing.
private struct LearningCard: View {
    @ObservedObject var companionManager: CompanionManager
    /// The Efficiency card above owns the ledger rows; judging and reviewing
    /// both append to `traces.jsonl`, so they hand the refresh back to the page.
    var onEfficiencyRefresh: () -> Void

    // M14 — learning loop, all off the turn path. The review runs only when
    // the button is pressed; the judge runs only from its own button; the
    // policy refresh happens on page appear (see `.task`) rather than on every
    // turn, so learning costs a chat nothing.
    @State private var isJudging = false
    @State private var judgeStatusLine = ""
    @State private var isReviewing = false
    @State private var learningStatusLine = ""
    @State private var learningOutcome: SpecSearch.Outcome?
    @State private var approvedGuidance = ""
    @State private var policyStatusLine = ""
    @State private var recentSessions: [SpecSearch.Session] = []
    /// Set the moment a pending diff is approved or rejected, so the
    /// diagnosis that produced it stays on screen instead of vanishing.
    @State private var pendingDiffResolved = false

    private static let sessionTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    var body: some View {
        HomeCard(title: "Learning") {
            Text(
                companionManager.selectedModel == "auto"
                    ? "Auto is on — every turn's route, class and reward are recorded, "
                        + "and this page recomputes which tier each class should use."
                    : "Set the model to Auto to let the router act on this. Recording "
                        + "happens either way, so the evidence is ready when you switch."
            )
            .font(.system(size: 12))
            .foregroundColor(HomeTheme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)

            if !policyStatusLine.isEmpty {
                Text("router: \(policyStatusLine)")
                    .font(.system(size: 11))
                    .foregroundColor(HomeTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()
                .overlay(HomeTheme.fill(0.06))

            // The judge: scores finished turns so the router's composite
            // has its 40% quality term. Never runs on a chat turn — only
            // from this button — and is capped at 3 verdicts a day.
            VStack(alignment: .leading, spacing: 6) {
                learningButton(title: isJudging ? "Judging…" : "Judge recent turns", disabled: isJudging) {
                    isJudging = true
                    judgeStatusLine = "scoring up to 3 turns…"
                    Task {
                        let judged = await TraceJudge.judgeSampledTurns()
                        isJudging = false
                        judgeStatusLine = judged == 0
                            ? "nothing new to judge — the budget is spent or every turn is already scored"
                            : "scored \(judged) turn(s) — these verdicts now count toward the router's composite"
                        // The composite is rendered on the router line above;
                        // refresh it here so the card never claims an update
                        // it isn't showing.
                        refreshPolicyLine()
                        onEfficiencyRefresh()
                    }
                }
                statusLine(judgeStatusLine, active: isJudging)
            }

            Divider()
                .overlay(HomeTheme.fill(0.06))

            // Spec search: diagnose → plan → gate → record. Auto edits
            // apply only when the gate passes; review edits come back as
            // a diff the user approves or rejects.
            VStack(alignment: .leading, spacing: 6) {
                learningButton(title: isReviewing ? "Reviewing…" : "Review & improve", disabled: isReviewing) {
                    isReviewing = true
                    learningStatusLine = "reading traces…"
                    Task {
                        let outcome = await SpecSearch.run()
                        isReviewing = false
                        learningOutcome = outcome
                        pendingDiffResolved = false
                        let clusters = outcome.session.diagnosis.clusters.count
                        learningStatusLine = outcome.session.gate.passed
                            ? "\(clusters) cluster(s) · gate passed — \(outcome.session.gate.reason)"
                            : "nothing proposed — \(outcome.session.gate.reason)"
                        // A gate-passing session can land an auto edit, so the
                        // policy line and the session history are both stale
                        // the moment this returns.
                        refreshPolicyLine()
                        refreshGuidance()
                        refreshSessions()
                        onEfficiencyRefresh()
                    }
                }
                statusLine(learningStatusLine, active: isReviewing)
            }

            if let diagnosis = learningOutcome?.session.diagnosis, !diagnosis.clusters.isEmpty {
                ForEach(diagnosis.clusters) { cluster in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(cluster.summary)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(HomeTheme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("\(cluster.evidence.count) trace(s) · class \(cluster.queryClass) · route \(cluster.route)")
                            .font(.system(size: 11))
                            .foregroundColor(HomeTheme.textSecondary)
                    }
                    .padding(.top, 4)
                }
                if let hypothesis = diagnosis.hypothesis {
                    Text("hypothesis: \(hypothesis)")
                        .font(.system(size: 11))
                        .foregroundColor(HomeTheme.textSecondary)
                        .italic()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // The review-tier diff: shown, never auto-applied. Approving or
            // rejecting hides only this block — the diagnosis that produced it
            // stays on screen.
            if let pending = learningOutcome?.pendingApproval, !pendingDiffResolved {
                VStack(alignment: .leading, spacing: 6) {
                    Text("proposed — prompt unchanged until you approve")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(DS.Colors.warningText)
                    Text(pending.proposedValue)
                        .font(.system(size: 11))
                        .foregroundColor(HomeTheme.textPrimary)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(HomeTheme.fill(0.04))
                        )
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        learningButton(title: "Approve", disabled: false) {
                            SpecSearch.approveGuidance(pending)
                            refreshGuidance()
                            pendingDiffResolved = true
                            learningStatusLine = "approved — the prompt now carries an append-only guidance block"
                        }
                        learningButton(title: "Reject", disabled: false) {
                            pendingDiffResolved = true
                            learningStatusLine = "rejected — nothing was written"
                        }
                    }
                }
                .padding(.top, 6)
            }

            if !approvedGuidance.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("guidance currently in the prompt")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(HomeTheme.textSecondary)
                    Text(approvedGuidance)
                        .font(.system(size: 11))
                        .foregroundColor(HomeTheme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    learningButton(title: "Roll back", disabled: false) {
                        SpecSearch.rollbackGuidance()
                        refreshGuidance()
                        learningStatusLine = "rolled back — the prompt is byte-identical to before"
                    }
                }
                .padding(.top, 6)
            }

            // Session history — the append-only spec-sessions.jsonl, newest
            // first. What a previous review decided, without re-running it.
            if !recentSessions.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("recent reviews")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(HomeTheme.textSecondary)
                    ForEach(recentSessions) { session in
                        Text(Self.sessionLine(session))
                            .font(.system(size: 11))
                            .foregroundColor(HomeTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, 6)
            }
        }
        .task {
            // M14 — where the learning loop closes: recompute the policy on
            // Settings appear (never on a turn), so learning costs a chat
            // nothing while Auto still acts on new evidence the next turn.
            refreshPolicyLine()
            refreshGuidance()
            refreshSessions()
        }
    }

    /// One status line per action, stacked under its button: a spinner only
    /// while that call is in flight, and text that wraps instead of squeezing
    /// the control beside it.
    @ViewBuilder
    private func statusLine(_ text: String, active: Bool) -> some View {
        if !text.isEmpty {
            HStack(spacing: 6) {
                if active {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(text)
                    .font(.system(size: 11))
                    .foregroundColor(HomeTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func refreshPolicyLine() {
        let policy = CompanionRouter.refreshPolicy()
        policyStatusLine = policy.isEmpty
            ? "no class has reached \(CompanionRouter.minimumLearnedSamples) samples yet — the heuristic is still routing"
            : policy.tiersByClass
                .sorted { $0.key < $1.key }
                .map { "\($0.key) → \($0.value.tier) (\($0.value.samples) samples, \(String(format: "%.2f", $0.value.composite)) composite)" }
                .joined(separator: " · ")
    }

    private func refreshGuidance() {
        approvedGuidance = SpecSearch.currentGuidance()
    }

    private func refreshSessions() {
        // spec-sessions.jsonl is append-only, so file order is oldest first.
        recentSessions = Array(SpecSearch.sessions().reversed().prefix(5))
    }

    /// M14 — the Learning actions share one control so the card reads as one
    /// surface. Gel styling comes from the shared `GelButtonStyle` (M2), so
    /// these look like every other button on this page.
    private func learningButton(
        title: String,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(HomeTheme.textPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
        }
        .buttonStyle(GelButtonStyle())
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
    }

    private static func sessionLine(_ session: SpecSearch.Session) -> String {
        let verdict = session.gate.passed ? "gate passed" : "nothing proposed"
        var line = "\(sessionTimeFormatter.string(from: session.createdAt)) · \(verdict) · "
            + "\(session.diagnosis.clusters.count) cluster(s)"
        if !session.appliedEdits.isEmpty {
            line += " · \(session.appliedEdits.count) edit(s) applied"
        }
        return line
    }
}

// MARK: - Memory card (M15)

/// Settings → Memory: folder picker, the index run, and a test search. It
/// owns its state — and its own page-appear refresh — exactly like
/// `LearningCard`: a status flip re-renders this card only, and indexing
/// runs off the main actor so a big folder can never beachball the app.
private struct MemoryCard: View {
    @State private var folderPath = UserDefaults.standard.string(forKey: MemoryStore.folderDefaultsKey) ?? ""
    @State private var statusLine = ""
    @State private var isIndexing = false
    @State private var indexStatusLine = ""
    @State private var testQuery = ""
    @State private var testStatusLine = ""

    private static let indexTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, HH:mm"
        return formatter
    }()

    var body: some View {
        HomeCard(title: "Memory") {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Indexed folder")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(HomeTheme.textPrimary)
                    Text(folderPath.isEmpty
                        ? "none yet — pick a folder of notes or documents"
                        : MemoryStore.shortenedPath(folderPath))
                        .font(.system(size: 12))
                        .foregroundColor(HomeTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button {
                    chooseFolder()
                } label: {
                    Text("Choose folder…")
                }
                .buttonStyle(GelButtonStyle())
            }

            if !statusLine.isEmpty {
                Text(statusLine)
                    .font(.system(size: 12))
                    .foregroundColor(HomeTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()
                .overlay(HomeTheme.fill(0.06))

            VStack(alignment: .leading, spacing: 6) {
                Button {
                    runIndex()
                } label: {
                    Text(isIndexing ? "Indexing…" : "Index")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(HomeTheme.textPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .buttonStyle(GelButtonStyle())
                .disabled(isIndexing || folderPath.isEmpty)
                .opacity(isIndexing || folderPath.isEmpty ? 0.5 : 1)
                statusLineView(indexStatusLine, active: isIndexing)
            }

            Divider()
                .overlay(HomeTheme.fill(0.06))

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    TextField("test search — try a word from your notes", text: $testQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .foregroundColor(HomeTheme.textPrimary)
                        .padding(10)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(HomeTheme.inset)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .stroke(HomeTheme.fill(0.08), lineWidth: 1)
                                )
                        )
                    Button {
                        runTestSearch()
                    } label: {
                        Text("Search")
                    }
                    .buttonStyle(GelButtonStyle())
                }
                statusLineView(testStatusLine, active: false)
            }

            Text(memoryFootnote)
                .font(.system(size: 11))
                .foregroundColor(HomeTheme.textSecondary)
                .opacity(0.85)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task {
            refreshStatus()
        }
    }

    private var memoryFootnote: String {
        "What this does: when your message matches an indexed file, up to 1.5 KB of it "
            + "rides along to the brain with the question. Keyword search only — no semantic "
            + "search yet (OpenJarvis's other backends need embedding models this app doesn't "
            + "pull). Indexed text never leaves this Mac otherwise. Hidden files, secrets and "
            + "binaries are skipped; PDFs are included. Deleting a file drops it at the next run."
    }

    /// One status line per action, stacked under its button (the same shape
    /// `LearningCard` uses): a spinner only while that run is in flight.
    @ViewBuilder
    private func statusLineView(_ text: String, active: Bool) -> some View {
        if !text.isEmpty {
            HStack(spacing: 6) {
                if active {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(text)
                    .font(.system(size: 11))
                    .foregroundColor(HomeTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose a folder to index into memory"
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        folderPath = url.path
        UserDefaults.standard.set(url.path, forKey: MemoryStore.folderDefaultsKey)
        indexStatusLine = ""
        testStatusLine = ""
        refreshStatus()
    }

    private func runIndex() {
        let path = folderPath
        guard !path.isEmpty else { return }
        isIndexing = true
        indexStatusLine = "walking \(MemoryStore.shortenedPath(path))…"
        Task {
            // Off the main actor: the walk + read + chunk + write of a real
            // folder takes seconds and must never block the UI (M10.b rule).
            let result = await Task.detached(priority: .utility) {
                MemoryStore.reindex(folderPath: path)
            }.value
            isIndexing = false
            if let failure = result.failure {
                indexStatusLine = "index failed — \(failure)"
            } else {
                indexStatusLine = "indexed \(result.indexedFiles) file(s) → \(result.chunkCount) chunk(s) "
                    + "in \(String(format: "%.1f", result.seconds))s"
            }
            refreshStatus()
        }
    }

    private func runTestSearch() {
        let query = testQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        let hits = MemoryStore.search(query: query)
        testStatusLine = hits.isEmpty
            ? "no match"
            : "\(hits.count) hit(s) — top: \(MemoryStore.shortenedPath(hits[0].source)) "
                + "(score \(String(format: "%.2f", hits[0].score)))"
        BrainLog.line(
            "mem: test search \"\(EfficiencyLedger.scrubbedExcerpt(query))\" → \(hits.count) hit(s)"
        )
    }

    private func refreshStatus() {
        let status = MemoryStore.status()
        guard let folder = status.folderPath, !folder.isEmpty else {
            statusLine = ""
            return
        }
        if status.chunkCount == 0 {
            statusLine = "not indexed yet — press Index"
            return
        }
        var line = "\(status.chunkCount) chunk(s) from \(status.fileCount) file(s)"
        if let lastIndexed = status.lastIndexedAt {
            line += " · indexed \(Self.indexTimeFormatter.string(from: lastIndexed))"
        }
        statusLine = line
    }
}

private struct HomePermissionRow: View {
    let name: String
    let granted: Bool

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(granted ? DS.Colors.success : DS.Colors.warning)
                .frame(width: 7, height: 7)
                .shadow(color: (granted ? DS.Colors.success : DS.Colors.warning).opacity(0.6), radius: 3)
            Text(name)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(HomeTheme.textPrimary)
            Spacer()
            Text(granted ? "Granted" : "Needed")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(granted ? DS.Colors.success : DS.Colors.warningText)
        }
    }
}


// MARK: - Connectors (C10)

/// Calendar, Reminders, Contacts, Notes and the music player — each with
/// its status and a Connect button that triggers the one-time macOS prompt.
private struct ConnectorsCard: View {
    @ObservedObject var connectors: LocalConnectorsManager
    @ObservedObject var google: GoogleWorkspaceManager

    var body: some View {
        HomeCard(title: "Connectors") {
            googleRow
            Divider().overlay(HomeTheme.fill(0.06))
            ForEach(Array(LocalConnector.allCases.enumerated()), id: \.element) { index, connector in
                if index > 0 {
                    Divider().overlay(HomeTheme.fill(0.06))
                }
                row(connector)
            }
            if let message = connectors.lastMessage {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundColor(HomeTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Everything stays on this Mac — no accounts or keys. Ask things like \"what's on my calendar tomorrow?\", \"add dentist friday at 10 to my calendar\" or \"what's Ama's number?\".")
                .font(.system(size: 11))
                .foregroundColor(HomeTheme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { connectors.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            connectors.refresh()
        }
    }

    /// C11 — one Google sign-in for Calendar + Drive (reuses the Gmail
    /// OAuth client; its own token, so mail is untouched).
    private var googleRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "g.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 28, height: 28)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(hex: "#4285F4")))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Google Calendar & Drive")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(HomeTheme.textPrimary)
                        statusChip(google.isConnected ? .connected : .notConnected)
                    }
                    Text(google.isConnected
                         ? (google.email.map { "Signed in as \($0)." } ?? "Signed in.")
                         : "Reads and adds Google Calendar events; searches Drive and reads Docs.")
                        .font(.system(size: 11))
                        .foregroundColor(HomeTheme.textSecondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                if google.isConnecting {
                    ProgressView().controlSize(.small)
                } else if google.isConnected {
                    Button("Disconnect") { Task { await google.disconnect() } }
                        .buttonStyle(GelButtonStyle())
                } else {
                    Button("Connect") { Task { await google.connect() } }
                        .buttonStyle(GelButtonStyle(accentTint: true))
                }
            }
            if let message = google.lastMessage {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundColor(HomeTheme.textSecondary)
            }
            if !google.isConnected {
                Text("One-time setup: in the Google Cloud project behind your Gmail sign-in, enable \"Google Calendar API\" and \"Google Drive API\" (APIs & Services → Library). Uses the same Google client as Mail — no new key.")
                    .font(.system(size: 11))
                    .foregroundColor(HomeTheme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func row(_ connector: LocalConnector) -> some View {
        let status = connectors.status(of: connector)
        let isConnecting = connectors.connecting.contains(connector)
        return HStack(spacing: 10) {
            Image(systemName: connector.systemImage)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(hex: connector.tint)))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(connector.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(HomeTheme.textPrimary)
                    statusChip(status)
                }
                Text(connector.detail)
                    .font(.system(size: 11))
                    .foregroundColor(HomeTheme.textSecondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            if isConnecting {
                ProgressView().controlSize(.small)
            } else {
                switch status {
                case .connected:
                    Button("Turn off") { connectors.disconnect(connector) }
                        .buttonStyle(GelButtonStyle())
                case .denied:
                    Button("Open Settings") { connectors.disconnect(connector) }
                        .buttonStyle(GelButtonStyle())
                case .notConnected:
                    Button("Connect") {
                        Task { await connectors.connect(connector) }
                    }
                    .buttonStyle(GelButtonStyle(accentTint: true))
                }
            }
        }
    }

    private func statusChip(_ status: LocalConnectorStatus) -> some View {
        let (text, color): (String, Color) = {
            switch status {
            case .connected: return ("on", Color(hex: "#22C55E"))
            case .denied: return ("blocked", Color(hex: "#F59E0B"))
            case .notConnected: return ("off", HomeTheme.textTertiary)
            }
        }()
        return Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.14)))
    }
}

// MARK: - Chats (delete all)

/// "Delete all chats" — asks once (the button turns red), then removes every
/// conversation and its memory.
private struct ChatsCard: View {
    @ObservedObject var companionManager: CompanionManager
    @State private var isArmed = false

    var body: some View {
        HomeCard(title: "Chats") {
            let count = companionManager.conversations.count
            HStack {
                Text(count == 0 ? "No saved chats." : "\(count) saved chat\(count == 1 ? "" : "s"). Hover a chat in the sidebar to delete just that one.")
                    .font(.system(size: 12))
                    .foregroundColor(HomeTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if count > 0 {
                    if isArmed {
                        Button("Cancel") { isArmed = false }
                            .buttonStyle(GelButtonStyle())
                        Button {
                            companionManager.deleteAllConversations()
                            isArmed = false
                        } label: {
                            Text("Delete all \(count)")
                                .foregroundColor(Color(hex: "#DC2626"))
                        }
                        .buttonStyle(GelButtonStyle())
                    } else {
                        Button("Delete all chats") { isArmed = true }
                            .buttonStyle(GelButtonStyle())
                    }
                }
            }
            if isArmed {
                Text("This can't be undone — the chats and what Clicky remembers from them are erased.")
                    .font(.system(size: 11))
                    .foregroundColor(Color(hex: "#DC2626"))
            }
        }
    }
}
