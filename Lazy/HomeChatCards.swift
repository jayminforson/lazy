//
//  HomeChatCards.swift
//  Clicky
//
//  Cards that sit above the chat in Home (UI5 — moved here from the retired
//  notch chat sheet when Home became the one surface that grows out of the
//  notch): the [GUIDE:] walkthrough checklist and the M6.4 email-draft
//  approval card. Dark notch-card language from ClickyUIKit.
//

import SwiftUI

// MARK: - Walkthrough checklist card

/// Checklist shown while a [GUIDE:...] walkthrough is active: steps with the
/// current one highlighted, Next (or Done on the last step) advancing
/// locally without a brain call. Taps behave like typed "next"/"done".
struct GuideWalkthroughCard: View {
    @ObservedObject var companionManager: CompanionManager

    private var isOnLastStep: Bool {
        companionManager.activeGuideStepIndex >= companionManager.activeGuideSteps.count - 1
    }

    var body: some View {
        NotchCard(accent: ClickyTheme.accentBlue) {
            HStack(spacing: 6) {
                CardEyebrow(systemImage: "list.number", text: "Walkthrough", tint: ClickyTheme.notchTextSecondary)
                Spacer()
                Text("\(companionManager.activeGuideStepIndex + 1)/\(companionManager.activeGuideSteps.count)")
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundColor(ClickyTheme.notchTextTertiary)
            }

            ForEach(Array(companionManager.activeGuideSteps.enumerated()), id: \.offset) { enumeratedStep in
                let isCurrentStep = enumeratedStep.offset == companionManager.activeGuideStepIndex
                HStack(alignment: .top, spacing: 8) {
                    Text("\(enumeratedStep.offset + 1)")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(isCurrentStep ? .white : ClickyTheme.notchTextTertiary)
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(isCurrentStep ? ClickyTheme.accentBlue : HomeTheme.fill(0.08)))
                    Text(enumeratedStep.element.text)
                        .font(.system(size: 12, weight: isCurrentStep ? .semibold : .regular))
                        .foregroundColor(isCurrentStep ? ClickyTheme.notchTextPrimary : ClickyTheme.notchTextTertiary)
                        .strikethrough(enumeratedStep.offset < companionManager.activeGuideStepIndex, color: ClickyTheme.notchTextTertiary)
                        .padding(.top, 1)
                    Spacer(minLength: 0)
                }
            }

            HStack(spacing: 8) {
                ClickyPillButton(
                    title: isOnLastStep ? "Last step" : "Next",
                    style: .darkPrimary,
                    isEnabled: !isOnLastStep,
                    action: { companionManager.deliverGuideIntentAndSpeak(.advance) }
                )
                ClickyPillButton(
                    title: "Done",
                    style: .darkSecondary,
                    action: { companionManager.deliverGuideIntentAndSpeak(.finish) }
                )
                Spacer()
            }
            .pointerCursor()
            .padding(.top, 2)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }
}

/// M6.4 — the email-draft approval card. The reply body is reviewed right
/// here in the sheet; "send" runs the hash-verified send (a physical click
/// IS the approval), "discard" drops the draft. The voice/typed "reply to
/// X" path parks the same draft behind the M5.3 yes/no instead.
struct DraftApprovalCardView: View {
    @ObservedObject var mailManager: MailManager
    var companionManager: CompanionManager
    let draft: MailManager.MailDraft

    var body: some View {
        NotchCard {
            CardEyebrow(systemImage: "envelope.fill", text: "Draft reply to \(draft.toName)", tint: ClickyTheme.notchTextSecondary)

            Text(draft.subject)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(ClickyTheme.notchTextPrimary)
                .lineLimit(1)

            Text(draft.body)
                .font(.system(size: 12))
                .foregroundColor(ClickyTheme.notchTextSecondary)
                .lineLimit(6)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                ClickyPillButton(title: "Send", systemImage: "paperplane.fill", style: .darkPrimary) {
                    let draftID = draft.id
                    Task {
                        let outcomeLine = await mailManager.sendDraft(draftID)
                        await companionManager.speakOutcomeLine(outcomeLine)
                    }
                }
                ClickyPillButton(title: "Discard", style: .darkSecondary) {
                    mailManager.discardDraft(draft.id)
                }
                Spacer()
            }
            .pointerCursor()
            .padding(.top, 2)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }
}
