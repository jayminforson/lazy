//
//  GelStyles.swift
//  Clicky
//
//  UI2 — the "calmer look": flat cards, pill buttons, plain switches and a
//  flat check disc, adaptive to light and dark mode (HomeTheme). The names
//  are kept from the earlier glossy "gel" language (M2) so every call site
//  — Home pages, the welcome tour — picks up the new look unchanged.
//

import SwiftUI
import AppKit

// MARK: - Surface

/// A flat card: solid fill, hairline edge, faint lift.
struct GelSurfaceModifier: ViewModifier {
    var cornerRadius: CGFloat = 20
    var fill: Color = HomeTheme.card

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(fill)
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .stroke(HomeTheme.cardStroke, lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(0.10), radius: 12, x: 0, y: 4)
            )
    }
}

extension View {
    /// Applies the shared flat card treatment.
    func gelSurface(cornerRadius: CGFloat = 20) -> some View {
        self.modifier(GelSurfaceModifier(cornerRadius: cornerRadius))
    }
}

// MARK: - Button

/// Pill button: blue and filled when `accentTint`, otherwise a neutral tint.
struct GelButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 14
    var accentTint: Bool = false

    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(accentTint ? .white : HomeTheme.textPrimary)
            .padding(.vertical, 9)
            .padding(.horizontal, 18)
            .background(
                Capsule()
                    .fill(fillColor(isPressed: configuration.isPressed))
            )
            .overlay(
                Capsule()
                    .stroke(accentTint ? Color.clear : HomeTheme.cardStroke, lineWidth: 1)
            )
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.15), value: isHovered)
            .onHover { hovering in
                isHovered = hovering
                if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            }
    }

    private func fillColor(isPressed: Bool) -> Color {
        if accentTint {
            return HomeTheme.accent.opacity(isPressed ? 0.80 : (isHovered ? 0.90 : 1))
        }
        return HomeTheme.fill(isPressed ? 0.14 : (isHovered ? 0.10 : 0.06))
    }
}

// MARK: - Switch

/// A plain switch: blue when on, neutral when off, white thumb.
struct GelSwitchStyle: ToggleStyle {
    private let trackWidth: CGFloat = 38
    private let trackHeight: CGFloat = 22
    private let thumbSize: CGFloat = 18

    func makeBody(configuration: Configuration) -> some View {
        let isOn = configuration.isOn

        Capsule()
            .fill(isOn ? HomeTheme.accent : HomeTheme.fill(0.16))
            .overlay(
                Circle()
                    .fill(Color.white)
                    .frame(width: thumbSize, height: thumbSize)
                    .shadow(color: .black.opacity(0.22), radius: 2, x: 0, y: 1)
                    .offset(x: isOn ? (trackWidth - thumbSize) / 2 - 2 : -(trackWidth - thumbSize) / 2 + 2)
                    .animation(.spring(response: 0.25, dampingFraction: 0.8), value: isOn)
            )
            .frame(width: trackWidth, height: trackHeight)
            .contentShape(Capsule())
            .onHover { hovering in
                if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            }
            .onTapGesture {
                withAnimation { configuration.$isOn.wrappedValue.toggle() }
            }
    }
}

// MARK: - Checkmark

/// Small flat success disc with a check — skills lists and completion rows.
struct GelCheckmark: View {
    var size: CGFloat = 18

    var body: some View {
        ZStack {
            Circle()
                .fill(DS.Colors.success)
            Image(systemName: "checkmark")
                .font(.system(size: size * 0.5, weight: .bold))
                .foregroundColor(.white)
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Switch Convenience

extension ToggleStyle where Self == GelSwitchStyle {
    static var gel: GelSwitchStyle { GelSwitchStyle() }
}
