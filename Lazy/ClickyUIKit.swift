//
//  ClickyUIKit.swift
//  Clicky
//
//  UI1 — the shared visual language for the HeyClicky-style redesign:
//  the notch's near-black panel on a soft dot grid, iMessage-style chat
//  bubbles, the pill composer (blue mic, + attach, round send), pill buttons,
//  and the light "hanging" cards that float on the desktop with a blue ink
//  accent. Every component here is purely presentational — plain values in,
//  closures out — so each one can be rendered to an image outside the app
//  for review. Recreated from scratch (rule 7): shapes, SF Symbols and the
//  bundled OFL Patrick Hand font; no HeyClicky artwork.
//

import AppKit
import CoreText
import SwiftUI

// MARK: - Theme

enum ClickyTheme {
    // The notch pill itself — always near-black so it blends into the
    // hardware notch (also the eye capsules, which read best on black).
    static let notchBlack = Color(hex: "#0A0B0B")

    // Panels and chat surfaces — follow the Mac's light/dark appearance
    // (dynamic NSColors resolve per window, and switch live).
    static let surface = HomeTheme.adaptive(light: NSColor(hex: 0xF6F6F4), dark: NSColor(hex: 0x0A0B0B))
    static let dots = HomeTheme.adaptive(light: NSColor.black.withAlphaComponent(0.07), dark: NSColor.white.withAlphaComponent(0.10))
    static let notchCard = HomeTheme.adaptive(light: .white, dark: NSColor.white.withAlphaComponent(0.06))
    static let notchCardStroke = HomeTheme.adaptive(light: NSColor.black.withAlphaComponent(0.08), dark: NSColor.white.withAlphaComponent(0.08))
    static let notchTextPrimary = HomeTheme.adaptive(light: NSColor(hex: 0x1D1D1F), dark: NSColor(hex: 0xF2F2F3))
    static let notchTextSecondary = HomeTheme.adaptive(light: NSColor(hex: 0x6E6E73), dark: NSColor(hex: 0x9A9BA0))
    static let notchTextTertiary = HomeTheme.adaptive(light: NSColor(hex: 0x98989D), dark: NSColor(hex: 0x6B6C71))

    // Accent.
    static let accentBlue = Color(hex: "#2F7CF6")
    static let userBubble = Color(hex: "#2F7CF6")
    static let assistantBubble = HomeTheme.adaptive(light: NSColor(hex: 0xE9E9EB), dark: NSColor(hex: 0x26272B))

    // Hanging cards — warm white in light mode, graphite in dark mode.
    static let card = HomeTheme.adaptive(light: NSColor(hex: 0xFBFBF9), dark: NSColor(hex: 0x242528))
    static let cardRaised = HomeTheme.adaptive(light: .white, dark: NSColor(hex: 0x303136))
    static let cardTextPrimary = HomeTheme.adaptive(light: NSColor(hex: 0x1D1D1F), dark: NSColor(hex: 0xF2F2F3))
    static let cardTextSecondary = HomeTheme.adaptive(light: NSColor(hex: 0x6E6E73), dark: NSColor(hex: 0xA1A1A6))
    static let cardStroke = HomeTheme.adaptive(light: NSColor.black.withAlphaComponent(0.07), dark: NSColor.white.withAlphaComponent(0.09))
    /// Blue ink on paper (the yellow plan pad, sticky popup) — fixed.
    static let inkBlue = Color(hex: "#2E6BE6")
    /// Blue ink on a hanging card — brighter in dark mode so it stays legible.
    static let inkOnCard = HomeTheme.adaptive(light: NSColor(hex: 0x2E6BE6), dark: NSColor(hex: 0x7AA7FF))
    static let padYellow = Color(hex: "#FFF5C7")
    static let padRule = Color(hex: "#EADF9F")

    // Status.
    static let needsYou = Color(hex: "#F59E0B")
    static let success = Color(hex: "#34C759")
    static let failure = Color(hex: "#FF453A")

    // MARK: Ink font (bundled Patrick Hand, OFL — see NOTICE.md)

    static let inkFontName = "Patrick Hand"
    private static var didRegisterInkFont = false

    /// Registers the bundled handwriting font once per process. Shared with
    /// the sticky board, which calls this instead of registering it twice.
    static func registerInkFontIfNeeded() {
        guard !didRegisterInkFont else { return }
        didRegisterInkFont = true
        guard let fontURL = Bundle.main.url(forResource: "PatrickHand-Regular", withExtension: "ttf") else { return }
        CTFontManagerRegisterFontsForURL(fontURL as CFURL, .process, nil)
    }

    /// The handwritten "ink" face, falling back to the rounded system font.
    static func inkFont(_ size: CGFloat) -> Font {
        registerInkFontIfNeeded()
        if NSFont(name: inkFontName, size: size) != nil {
            return .custom(inkFontName, size: size)
        }
        return .system(size: size, design: .rounded)
    }
}

// MARK: - Dot grid

/// The soft dot grid every notch surface stands on.
struct DotGridBackground: View {
    var spacing: CGFloat = 14
    var dotDiameter: CGFloat = 1.6
    var dotColor: Color = ClickyTheme.dots

    var body: some View {
        Canvas { context, size in
            let radius = dotDiameter / 2
            var row: CGFloat = spacing / 2
            while row < size.height {
                var column: CGFloat = spacing / 2
                while column < size.width {
                    let dot = CGRect(x: column - radius, y: row - radius, width: dotDiameter, height: dotDiameter)
                    context.fill(Path(ellipseIn: dot), with: .color(dotColor))
                    column += spacing
                }
                row += spacing
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Chat

/// "Today 9:04 AM" between groups of messages.
struct ChatDayDivider: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundColor(ClickyTheme.notchTextTertiary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "h:mm a"
        return formatter
    }()

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d"
        return formatter
    }()

    /// "Today 9:04 AM", "Yesterday 6:10 PM", "Nov 3 2:15 PM".
    static func label(for date: Date) -> String {
        let calendar = Calendar.current
        let dayText: String
        if calendar.isDateInToday(date) {
            dayText = "Today"
        } else if calendar.isDateInYesterday(date) {
            dayText = "Yesterday"
        } else {
            dayText = dateFormatter.string(from: date)
        }
        return "\(dayText) \(timeFormatter.string(from: date))"
    }
}

/// One message bubble: blue on the right for the user, graphite on the left
/// for Clicky.
struct ChatBubble: View {
    let text: String
    let isUser: Bool
    var maximumWidth: CGFloat = 290

    var body: some View {
        HStack(spacing: 0) {
            if isUser { Spacer(minLength: 48) }
            Text(text)
                .font(.system(size: 13))
                .lineSpacing(2.5)
                .foregroundColor(isUser ? .white : ClickyTheme.notchTextPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .fill(isUser ? ClickyTheme.userBubble : ClickyTheme.assistantBubble)
                )
                .frame(maxWidth: maximumWidth, alignment: isUser ? .trailing : .leading)
            if !isUser { Spacer(minLength: 48) }
        }
    }
}

/// Clicky's bubble while a reply is still on its way.
struct TypingBubble: View {
    var body: some View {
        HStack(spacing: 0) {
            TimelineView(.periodic(from: .now, by: 0.35)) { timelineContext in
                let phase = Int(timelineContext.date.timeIntervalSinceReferenceDate / 0.35) % 4
                HStack(spacing: 4) {
                    ForEach(0..<3, id: \.self) { dotIndex in
                        Circle()
                            .fill(ClickyTheme.notchTextSecondary)
                            .frame(width: 5, height: 5)
                            .opacity(phase == dotIndex + 1 ? 1 : 0.35)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .fill(ClickyTheme.assistantBubble)
            )
            Spacer(minLength: 48)
        }
    }
}

/// The composer: a round blue mic on the left, then a pill holding the +
/// attach button, the text field and a round send button.
struct ClickyComposer: View {
    @Binding var text: String
    var placeholder: String = "Ask Clicky anything"
    var isListening: Bool = false
    var canSend: Bool
    var focus: FocusState<Bool>.Binding?
    let onMic: () -> Void
    let onAttach: () -> Void
    let onSend: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onMic) {
                Image(systemName: isListening ? "waveform" : "mic.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 30, height: 30)
                    .background(
                        Circle().fill(isListening ? ClickyTheme.failure : ClickyTheme.accentBlue)
                    )
            }
            .buttonStyle(.plain)
            .help(isListening ? "Stop dictating" : "Dictate")

            HStack(spacing: 6) {
                Button(action: onAttach) {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(ClickyTheme.notchTextSecondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("Attach files — images, text, or code")

                composerField

                Button(action: onSend) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(canSend ? .white : ClickyTheme.notchTextTertiary)
                        .frame(width: 24, height: 24)
                        .background(
                            Circle().fill(canSend ? ClickyTheme.accentBlue : HomeTheme.fill(0.10))
                        )
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
            }
            .padding(.leading, 6)
            .padding(.trailing, 4)
            .padding(.vertical, 4)
            .background(Capsule().fill(HomeTheme.fill(0.07)))
            .overlay(Capsule().stroke(HomeTheme.fill(0.10), lineWidth: 1))
        }
    }

    @ViewBuilder
    private var composerField: some View {
        let field = TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .foregroundColor(ClickyTheme.notchTextPrimary)
            .onSubmit(onSend)
        if let focus {
            field.focused(focus)
        } else {
            field
        }
    }
}

// MARK: - Buttons

/// Rounded pill buttons in the card language.
struct ClickyPillButton: View {
    enum Style {
        /// Blue "Do it" on a light card.
        case primary
        /// Outlined "Adjust" on a light card.
        case secondary
        /// Bare "Nah".
        case quiet
        /// Solid blue on a dark (notch) surface.
        case darkPrimary
        /// Translucent on a dark (notch) surface.
        case darkSecondary
    }

    let title: String
    var systemImage: String?
    var style: Style = .primary
    var isEnabled: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 9, weight: .bold))
                }
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
            }
            .foregroundColor(foreground)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(fill))
            .overlay(Capsule().stroke(stroke, lineWidth: 1))
            .opacity(isEnabled ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
    }

    private var foreground: Color {
        switch style {
        case .primary: return ClickyTheme.accentBlue
        case .secondary: return ClickyTheme.cardTextPrimary
        case .quiet: return ClickyTheme.cardTextSecondary
        case .darkPrimary: return .white
        case .darkSecondary: return ClickyTheme.notchTextPrimary
        }
    }

    private var fill: Color {
        switch style {
        case .primary: return ClickyTheme.accentBlue.opacity(0.12)
        case .secondary: return ClickyTheme.cardRaised
        case .quiet: return .clear
        case .darkPrimary: return ClickyTheme.accentBlue
        case .darkSecondary: return HomeTheme.fill(0.10)
        }
    }

    private var stroke: Color {
        switch style {
        case .primary: return ClickyTheme.accentBlue.opacity(0.35)
        case .secondary: return ClickyTheme.cardStroke
        case .quiet: return .clear
        case .darkPrimary: return .clear
        case .darkSecondary: return HomeTheme.fill(0.08)
        }
    }
}

/// A round icon button for the notch header.
struct NotchIconButton: View {
    let systemImage: String
    var isActive: Bool = false
    var help: String = ""
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(isActive ? .white : ClickyTheme.notchTextSecondary)
                .frame(width: 24, height: 24)
                .background(Circle().fill(isActive ? ClickyTheme.accentBlue : HomeTheme.fill(0.08)))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

// MARK: - Cards

/// A flat card that sits on the notch's dot grid.
struct NotchCard<Content: View>: View {
    var accent: Color?
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(ClickyTheme.notchCard)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(accent?.opacity(0.45) ?? ClickyTheme.notchCardStroke, lineWidth: 1)
            )
    }
}

/// Small-caps label + icon line used at the top of cards ("4 MIN").
struct CardEyebrow: View {
    let systemImage: String
    let text: String
    var tint: Color = ClickyTheme.cardTextSecondary

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .semibold))
            Text(text.uppercased())
                .font(.system(size: 9.5, weight: .semibold))
                .kerning(0.6)
        }
        .foregroundColor(tint)
    }
}

/// The light card that hangs on the desktop (agents, walkthrough steps):
/// warm white, generous corner radius, soft shadow, optional tilt.
struct HangingCard<Content: View>: View {
    var width: CGFloat
    var highlight: Color?
    var tiltDegrees: Double = 0
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6, content: content)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(width: width, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(ClickyTheme.card)
                    .shadow(color: Color.black.opacity(0.18), radius: 14, x: 0, y: 6)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(highlight?.opacity(0.85) ?? ClickyTheme.cardStroke, lineWidth: highlight == nil ? 1 : 1.5)
            )
            .rotationEffect(.degrees(tiltDegrees))
    }
}

/// A blue handwritten note line — the ink accent on hanging cards.
struct InkNote: View {
    let text: String
    var size: CGFloat = 15

    var body: some View {
        Text(text)
            .font(ClickyTheme.inkFont(size))
            .foregroundColor(ClickyTheme.inkOnCard)
            .lineLimit(2)
    }
}

// MARK: - Composite pieces (used by the app AND the preview renderer)

/// The notch sheet's top row: a small status dot + name, then round icon
/// buttons for Recents, Home and close.
struct NotchSheetHeader: View {
    var title: String = "clicky"
    var isShowingRecents: Bool
    let onRecents: () -> Void
    let onHome: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(ClickyTheme.accentBlue)
                .frame(width: 6, height: 6)
                .shadow(color: ClickyTheme.accentBlue.opacity(0.7), radius: 3)
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(ClickyTheme.notchTextPrimary)
            Spacer()
            NotchIconButton(systemImage: "clock.arrow.circlepath", isActive: isShowingRecents, help: "Recent chats", action: onRecents)
            NotchIconButton(systemImage: "house.fill", help: "Open Home", action: onHome)
            NotchIconButton(systemImage: "xmark", help: "Close", action: onClose)
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }
}

/// One background-agent card in the hanging-card language.
struct AgentStatusCard: View {
    enum Status {
        case queued, running, needsYou, done, failed, stopped

        var isFinished: Bool {
            switch self {
            case .done, .failed, .stopped: return true
            case .queued, .running, .needsYou: return false
            }
        }
    }

    static let width: CGFloat = 330
    static let height: CGFloat = 96

    let title: String
    let status: Status
    let detail: String
    let elapsedText: String
    let onAction: () -> Void

    var body: some View {
        HangingCard(width: Self.width, highlight: status == .needsYou ? ClickyTheme.needsYou : nil) {
            HStack(spacing: 6) {
                CardEyebrow(systemImage: eyebrowIcon, text: eyebrowText, tint: eyebrowTint)
                Spacer(minLength: 4)
                Text(elapsedText)
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundColor(ClickyTheme.cardTextSecondary)
                Button(action: onAction) {
                    Image(systemName: status.isFinished ? "xmark" : "stop.fill")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(ClickyTheme.cardTextSecondary)
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(HomeTheme.fill(0.08)))
                }
                .buttonStyle(.plain)
                .help(status.isFinished ? "Dismiss" : "Stop this agent")
            }
            Text(title)
                .font(.system(size: 13.5, weight: .bold))
                .foregroundColor(ClickyTheme.cardTextPrimary)
                .lineLimit(1)
            if status == .needsYou || status == .done {
                InkNote(text: detail, size: 14.5)
            } else {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundColor(status == .failed ? ClickyTheme.failure : ClickyTheme.cardTextSecondary)
                    .lineLimit(2)
            }
        }
        .frame(width: Self.width, height: Self.height, alignment: .top)
    }

    private var eyebrowIcon: String {
        switch status {
        case .queued: return "clock"
        case .running: return "sparkles"
        case .needsYou: return "questionmark.circle.fill"
        case .done: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        case .stopped: return "stop.circle.fill"
        }
    }

    private var eyebrowText: String {
        switch status {
        case .queued: return "Waiting"
        case .running: return "Working"
        case .needsYou: return "Needs you"
        case .done: return "Done"
        case .failed: return "Didn't finish"
        case .stopped: return "Stopped"
        }
    }

    private var eyebrowTint: Color {
        switch status {
        case .queued, .stopped: return ClickyTheme.cardTextSecondary
        case .running: return ClickyTheme.accentBlue
        case .needsYou: return ClickyTheme.needsYou
        case .done: return ClickyTheme.success
        case .failed: return ClickyTheme.failure
        }
    }
}

/// The on-screen walkthrough step, as a hanging card.
struct GuideStepHangingCard: View {
    static let width: CGFloat = 400

    let stepNumber: Int
    let stepCount: Int
    let stepText: String
    let onNext: () -> Void
    let onDone: () -> Void

    private var isLastStep: Bool { stepNumber >= stepCount }

    var body: some View {
        HangingCard(width: Self.width, highlight: nil) {
            CardEyebrow(systemImage: "list.number", text: "Step \(stepNumber) of \(stepCount)", tint: ClickyTheme.accentBlue)
            Text(stepText)
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(ClickyTheme.cardTextPrimary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                ClickyPillButton(title: isLastStep ? "Last step" : "Next", style: .primary, isEnabled: !isLastStep, action: onNext)
                ClickyPillButton(title: "Done", style: .secondary, action: onDone)
                Spacer()
                InkNote(text: "or just say \"next\"", size: 13)
            }
            .padding(.top, 4)
        }
    }
}

// MARK: - Home (UI2): adaptive light/dark tokens

/// Home, Settings and the welcome tour follow the Mac's light/dark mode:
/// a soft dotted background, flat cards, bigger page icons.
enum HomeTheme {
    static func adaptive(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }

    static let background = adaptive(light: NSColor(hex: 0xF3F3F1), dark: NSColor(hex: 0x121314))
    static let dots = adaptive(light: NSColor.black.withAlphaComponent(0.09), dark: NSColor.white.withAlphaComponent(0.07))
    static let card = adaptive(light: .white, dark: NSColor(hex: 0x242528))
    static let cardStroke = adaptive(light: NSColor.black.withAlphaComponent(0.07), dark: NSColor.white.withAlphaComponent(0.07))
    static let divider = adaptive(light: NSColor.black.withAlphaComponent(0.07), dark: NSColor.white.withAlphaComponent(0.06))
    static let textPrimary = adaptive(light: NSColor(hex: 0x1D1D1F), dark: NSColor(hex: 0xF2F2F3))
    static let textSecondary = adaptive(light: NSColor(hex: 0x6E6E73), dark: NSColor(hex: 0xA1A1A6))
    static let textTertiary = adaptive(light: NSColor(hex: 0x98989D), dark: NSColor(hex: 0x6B6C71))
    /// Inset wells (text fields, code bodies).
    static let inset = adaptive(light: NSColor.black.withAlphaComponent(0.04), dark: NSColor.black.withAlphaComponent(0.30))
    static let accent = ClickyTheme.accentBlue

    /// A neutral tint at the given strength: white-on-dark, black-on-light.
    static func fill(_ opacity: Double) -> Color {
        adaptive(
            light: NSColor.black.withAlphaComponent(min(opacity * 0.7, 1)),
            dark: NSColor.white.withAlphaComponent(opacity)
        )
    }
}

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}

/// A Home page's title row: a big rounded icon tile, the title, and an
/// optional one-line subtitle.
struct HomePageTitle: View {
    let systemImage: String
    let title: String
    var subtitle: String?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 20, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 44, height: 44)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(HomeTheme.accent)
                )
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundColor(HomeTheme.textPrimary)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundColor(HomeTheme.textSecondary)
                }
            }
        }
        .padding(.bottom, 4)
    }
}

// MARK: - Hanging task suggestions (UI3)

/// The black tag that drops from under the notch: a small-caps day and a
/// one-line headline ("3 things I can take off your plate").
struct SuggestionsHeaderTag: View {
    let eyebrow: String
    let headline: String
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(spacing: 2) {
                Text(eyebrow.uppercased())
                    .font(.system(size: 9, weight: .semibold))
                    .kerning(0.8)
                    .foregroundColor(ClickyTheme.notchTextTertiary)
                Text(headline)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(ClickyTheme.notchTextPrimary)
            }
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundColor(ClickyTheme.notchTextSecondary)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(HomeTheme.fill(0.10)))
            }
            .buttonStyle(.plain)
            .help("Hide these for now")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(ClickyTheme.surface)
                .shadow(color: Color.black.opacity(0.30), radius: 10, x: 0, y: 4)
        )
    }
}

/// One suggested job, hanging under the notch: source icon + time estimate,
/// an outcome-first title, a blue ink note, and Do it / Adjust / Nah.
struct TaskSuggestionCard: View {
    static let width: CGFloat = 244
    static let height: CGFloat = 178

    let sourceSymbol: String
    let minutes: Int
    let title: String
    let note: String
    var tiltDegrees: Double = 0
    var isHighlighted: Bool = false
    let onDoIt: () -> Void
    let onAdjust: () -> Void
    let onNah: () -> Void

    var body: some View {
        HangingCard(width: Self.width, highlight: isHighlighted ? ClickyTheme.accentBlue : nil, tiltDegrees: tiltDegrees) {
            CardEyebrow(systemImage: sourceSymbol, text: "\(max(minutes, 1)) min")
            Text(title)
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(ClickyTheme.cardTextPrimary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            InkNote(text: note, size: 14)
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                ClickyPillButton(title: "Do it", style: .primary, action: onDoIt)
                ClickyPillButton(title: "Adjust", style: .secondary, action: onAdjust)
                ClickyPillButton(title: "Nah", style: .quiet, action: onNah)
            }
        }
        .frame(width: Self.width, height: Self.height, alignment: .top)
    }
}

/// The yellow notepad that shows a job's plan before you say Do it.
struct PlanPad: View {
    static let width: CGFloat = 244

    let steps: [String]
    let deliverable: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("THE PLAN")
                .font(.system(size: 9.5, weight: .bold))
                .kerning(0.8)
                .foregroundColor(Color(hex: "#9A7B12"))
            ForEach(Array(steps.prefix(5).enumerated()), id: \.offset) { stepIndex, step in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(stepIndex + 1)")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(Color(hex: "#9A7B12"))
                    Text(step)
                        .font(.system(size: 12))
                        .foregroundColor(ClickyTheme.cardTextPrimary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !deliverable.isEmpty {
                Text("YOU'LL GET")
                    .font(.system(size: 9.5, weight: .bold))
                    .kerning(0.8)
                    .foregroundColor(Color(hex: "#9A7B12"))
                    .padding(.top, 4)
                Text(deliverable)
                    .font(ClickyTheme.inkFont(15))
                    .foregroundColor(ClickyTheme.inkBlue)
                    .lineLimit(2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .overlay(
                        Capsule()
                            .stroke(ClickyTheme.inkBlue.opacity(0.85), lineWidth: 1.4)
                            .rotationEffect(.degrees(-1.5))
                    )
            }
        }
        .padding(14)
        .frame(width: Self.width, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(ClickyTheme.padYellow)
                // Ruled lines, like a legal pad — drawn to the pad's own
                // size so they can never push the layout around.
                .overlay(
                    Canvas { context, size in
                        var lineY: CGFloat = 32
                        while lineY < size.height - 6 {
                            context.fill(
                                Path(CGRect(x: 0, y: lineY, width: size.width, height: 0.75)),
                                with: .color(ClickyTheme.padRule.opacity(0.6))
                            )
                            lineY += 18
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                )
                .shadow(color: Color.black.opacity(0.16), radius: 10, x: 0, y: 5)
        )
        .rotationEffect(.degrees(1.2))
    }
}

// MARK: - Home messenger window (UI4)

/// Dark palette of the messenger-style Home window.
enum HomeWindowTheme {
    // Follows the Mac's light/dark appearance (switches live).
    static let sidebar = HomeTheme.adaptive(light: NSColor(hex: 0xF0F0EE), dark: NSColor(hex: 0x1C1D1F))
    static let main = HomeTheme.adaptive(light: NSColor(hex: 0xFAFAF9), dark: NSColor(hex: 0x18191B))
    static let divider = HomeTheme.fill(0.06)
    static let rowSelected = HomeTheme.fill(0.09)
    static let rowHover = HomeTheme.fill(0.05)
    static let field = HomeTheme.fill(0.07)
    static let textPrimary = HomeTheme.adaptive(light: NSColor(hex: 0x1D1D1F), dark: NSColor(hex: 0xF2F2F3))
    static let textSecondary = HomeTheme.adaptive(light: NSColor(hex: 0x6E6E73), dark: NSColor(hex: 0x9C9DA2))
    static let textTertiary = HomeTheme.adaptive(light: NSColor(hex: 0x98989D), dark: NSColor(hex: 0x6E6F74))
}

/// A round avatar: a tinted disc with an SF Symbol or an initial.
struct ThreadAvatar: View {
    let tint: Color
    var systemImage: String?
    var initial: String?
    var size: CGFloat = 30

    var body: some View {
        ZStack {
            Circle()
                .fill(LinearGradient(colors: [tint.opacity(0.95), tint.opacity(0.70)], startPoint: .top, endPoint: .bottom))
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundColor(.white)
            } else if let initial {
                Text(initial)
                    .font(.system(size: size * 0.44, weight: .bold))
                    .foregroundColor(.white)
            }
        }
        .frame(width: size, height: size)
    }

    /// A stable, pleasant tint per conversation.
    static func tint(for id: UUID) -> Color {
        let palette = ["#E8789E", "#F4A259", "#7C9CF0", "#5CC8A8", "#B48CF2", "#F07C6C", "#61B8E8"]
        let index = abs(id.uuidString.hashValue) % palette.count
        return Color(hex: palette[index])
    }
}

/// One conversation in the sidebar: avatar, name, unread badge, preview, time.
struct HomeThreadRow: View {
    let avatar: ThreadAvatar
    let title: String
    let preview: String
    let timeText: String
    var unreadCount: Int = 0
    var isSelected: Bool = false
    var showsUnreadDot: Bool = false

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 9) {
            ZStack(alignment: .leading) {
                avatar
                if showsUnreadDot {
                    Circle()
                        .fill(ClickyTheme.accentBlue)
                        .frame(width: 6, height: 6)
                        .offset(x: -9)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(title.isEmpty ? "New chat" : title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(HomeWindowTheme.textPrimary)
                        .lineLimit(1)
                    if unreadCount > 0 {
                        Text("\(unreadCount)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(HomeWindowTheme.textPrimary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(HomeTheme.fill(0.14)))
                    }
                    Spacer(minLength: 4)
                    Text(timeText)
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundColor(HomeWindowTheme.textTertiary)
                        .lineLimit(1)
                }
                Text(preview.isEmpty ? " " : preview)
                    .font(.system(size: 11))
                    .foregroundColor(HomeWindowTheme.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isSelected ? HomeWindowTheme.rowSelected : (isHovered ? HomeWindowTheme.rowHover : .clear))
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }
}

/// A trash button that asks once before it acts: the first click turns it
/// into a red "Delete" pill, a second click within 3 s deletes, otherwise it
/// quietly resets. Used for chat deletion (sidebar rows + the chat toolbar).
struct ConfirmDeleteButton: View {
    var label: String = "Delete"
    var help: String = "Delete"
    let onConfirm: () -> Void

    @State private var isArmed = false
    @State private var disarmTask: Task<Void, Never>?

    var body: some View {
        Button {
            if isArmed {
                disarmTask?.cancel()
                isArmed = false
                onConfirm()
            } else {
                isArmed = true
                disarmTask?.cancel()
                disarmTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    if !Task.isCancelled { isArmed = false }
                }
            }
        } label: {
            Group {
                if isArmed {
                    Text(label)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color(hex: "#DC2626")))
                } else {
                    Image(systemName: "trash")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(HomeWindowTheme.textSecondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
            }
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .help(isArmed ? "Click again to delete" : help)
        .onDisappear { disarmTask?.cancel() }
    }
}

/// The sidebar's search field with a magnifier.
struct HomeSearchField: View {
    @Binding var text: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(HomeWindowTheme.textTertiary)
            TextField("Search", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundColor(HomeWindowTheme.textPrimary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(HomeWindowTheme.field))
    }
}

/// The empty main pane: Clicky's own character (a soft rounded body
/// wearing the eyes), a blue speech pill, the greeting and the push-to-talk
/// hint. Original artwork — shapes only.
struct HomeGreetingView<Eyes: View>: View {
    let tint: Color
    let greeting: String
    let hint: String
    var pillText: String = "Hi, how can I help?"
    let onPill: () -> Void
    @ViewBuilder let eyes: () -> Eyes

    var body: some View {
        VStack(spacing: 12) {
            ZStack(alignment: .bottom) {
                // The character: a soft "bean" body with the eyes.
                ZStack {
                    RoundedRectangle(cornerRadius: 44, style: .continuous)
                        .fill(LinearGradient(colors: [tint.opacity(0.95), tint.opacity(0.75)], startPoint: .top, endPoint: .bottom))
                        .frame(width: 118, height: 92)
                        .shadow(color: tint.opacity(0.35), radius: 18, x: 0, y: 8)
                    eyes()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(ClickyTheme.notchBlack.opacity(0.88)))
                        .offset(y: -8)
                }
                .padding(.bottom, 22)

                Button(action: onPill) {
                    HStack(spacing: 6) {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text(pillText)
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(
                        Capsule()
                            .fill(LinearGradient(colors: [Color(hex: "#5B9BFF"), ClickyTheme.accentBlue], startPoint: .top, endPoint: .bottom))
                    )
                    .overlay(Capsule().stroke(Color.white.opacity(0.35), lineWidth: 1))
                    .shadow(color: ClickyTheme.accentBlue.opacity(0.45), radius: 10, x: 0, y: 4)
                }
                .buttonStyle(.plain)
            }

            Text(greeting)
                .font(.system(size: 17, weight: .bold))
                .foregroundColor(HomeWindowTheme.textPrimary)
                .padding(.top, 4)
            Text(hint)
                .font(.system(size: 11.5))
                .foregroundColor(HomeWindowTheme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
    }

    /// "Good morning/afternoon/evening, <first name>."
    static func greeting(firstName: String, date: Date = Date()) -> String {
        let hour = Calendar.current.component(.hour, from: date)
        let partOfDay = hour < 12 ? "morning" : (hour < 18 ? "afternoon" : "evening")
        return firstName.isEmpty ? "Good \(partOfDay)." : "Good \(partOfDay), \(firstName)."
    }
}
