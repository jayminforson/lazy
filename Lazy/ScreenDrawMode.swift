//
//  ScreenDrawMode.swift
//  Clicky
//
//  S5 — pen mode: the user draws on their own screen to point at exactly
//  what they mean, in the same blue ink Clicky uses when IT draws.
//
//  Flow: press Control + Command + P (or the pen button in the notch peek /
//  Home) → the screen becomes a canvas → circle or underline anything (as
//  many strokes as you like; ⌘Z undoes, Esc leaves) → ask: hold
//  Control + Option and speak, or type in the little pen bar and press
//  Return. The question goes to the brain with:
//    • the strokes drawn onto the screenshot (screenshots exclude Clicky's
//      own windows, so the ink is re-drawn onto the captured image);
//    • a sharp full-resolution close-up of just the marked area (for an
//      underline, the line of text ABOVE it is included);
//    • the text inside the marked area, read on-device with Vision OCR;
//    • a note saying how many circles/underlines there are and that
//      "this/that" means the marked content.
//  After asking, the ink stays on screen while the answer comes, then fades.
//

import AppKit
import Combine
import SwiftUI
import Vision

/// One pen stroke, in AppKit global coordinates (bottom-left origin).
struct DrawnStroke {
    var points: [CGPoint]

    enum Kind { case underline, circle, mark }

    var bounds: CGRect {
        guard let first = points.first else { return .null }
        return points.dropFirst().reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    /// Flat and wide → underline; ends near its start → circle.
    var kind: Kind {
        let box = bounds
        guard points.count > 2, !box.isNull else { return .mark }
        if box.height <= 26, box.width >= 30, box.width / max(box.height, 1) > 3 { return .underline }
        if let first = points.first, let last = points.last,
           hypot(first.x - last.x, first.y - last.y) < max(30, max(box.width, box.height) * 0.35),
           box.width > 20, box.height > 14 {
            return .circle
        }
        return .mark
    }

    /// The screen area this stroke refers to: text sits ABOVE an underline,
    /// a circle means what's inside it.
    var referredArea: CGRect {
        let box = bounds
        switch kind {
        case .underline:
            return CGRect(x: box.minX - 6, y: box.minY - 6, width: box.width + 12, height: box.height + 42)
        case .circle, .mark:
            return box.insetBy(dx: -10, dy: -10)
        }
    }
}

/// What the user drew for one question.
struct DrawnMarks {
    let strokes: [DrawnStroke]

    /// The marked area on the screen with most of the ink.
    var focusArea: CGRect? {
        guard let screen = primaryScreen else { return nil }
        let areas = strokes.filter { screen.frame.contains(CGPoint(x: $0.bounds.midX, y: $0.bounds.midY)) }.map(\.referredArea)
        guard var union = areas.first else { return nil }
        for area in areas.dropFirst() { union = union.union(area) }
        let clipped = union.intersection(screen.frame)
        return clipped.isNull ? nil : clipped
    }

    var primaryScreen: NSScreen? {
        var counts: [Int: Int] = [:]
        for stroke in strokes {
            let center = CGPoint(x: stroke.bounds.midX, y: stroke.bounds.midY)
            if let index = NSScreen.screens.firstIndex(where: { $0.frame.contains(center) }) {
                counts[index, default: 0] += stroke.points.count
            }
        }
        guard let best = counts.max(by: { $0.value < $1.value })?.key else { return nil }
        return NSScreen.screens[best]
    }

    var summary: String {
        let underlines = strokes.filter { $0.kind == .underline }.count
        let circles = strokes.filter { $0.kind == .circle }.count
        let others = strokes.count - underlines - circles
        var parts: [String] = []
        if circles > 0 { parts.append("\(circles) circle\(circles == 1 ? "" : "s") around something") }
        if underlines > 0 { parts.append("\(underlines) underline\(underlines == 1 ? "" : "s") under text") }
        if others > 0 { parts.append("\(others) other mark\(others == 1 ? "" : "s")") }
        return parts.joined(separator: ", ")
    }

    // MARK: Onto the screenshot

    /// The capture's JPEG with the ink re-drawn on it, or nil when no stroke
    /// lands on that screen.
    func annotatedImage(_ capture: CompanionScreenCapture) -> Data? {
        let frame = capture.displayFrame
        let onScreen = strokes.filter { stroke in stroke.points.contains { frame.contains($0) } }
        guard !onScreen.isEmpty,
              let source = CGImageSourceCreateWithData(capture.imageData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let context = CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let scaleX = CGFloat(capture.screenshotWidthInPixels) / frame.width
        let scaleY = CGFloat(capture.screenshotHeightInPixels) / frame.height
        // CGContext is bottom-left like AppKit, so only the offset + scale apply.
        func imagePoint(_ point: CGPoint) -> CGPoint {
            CGPoint(x: (point.x - frame.minX) * scaleX, y: (point.y - frame.minY) * scaleY)
        }
        context.setStrokeColor(ScreenDrawModeManager.inkColor.cgColor)
        context.setLineWidth(4)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for stroke in onScreen {
            guard let first = stroke.points.first else { continue }
            context.beginPath()
            context.move(to: imagePoint(first))
            for point in stroke.points.dropFirst() { context.addLine(to: imagePoint(point)) }
            context.strokePath()
        }
        guard let marked = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: marked).representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }

    // MARK: OCR

    /// On-device text recognition over the close-up (Vision, accurate).
    static func recognizedText(in imageData: Data) async -> String? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> String? in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : String(text.prefix(1_500))
        }.value
    }

    func promptNote(hasCloseUp: Bool, recognizedText: String?) -> String {
        var note = "the user used Clicky's pen to mark their screen before asking — \(summary). the marks are drawn in blue on the screenshot"
        if hasCloseUp { note += ", and the LAST image is a sharp close-up of exactly the marked area" }
        note += ". \"this\", \"that\", \"here\" mean what they marked (the text above an underline, or what's inside a circle) — answer specifically about it."
        if let recognizedText {
            note += "\ntext inside the marked area (read on-device, may contain small OCR errors):\n\u{201C}\(recognizedText)\u{201D}"
        }
        return note
    }
}

// MARK: - Manager

@MainActor
final class ScreenDrawModeManager: ObservableObject {
    static let inkColor = NSColor(red: 0x33 / 255, green: 0x80 / 255, blue: 1, alpha: 1)

    @Published private(set) var isActive = false
    @Published private(set) var strokeCount = 0
    @Published var questionText = ""

    /// Wired by CompanionManager: a question typed in the pen bar.
    var onTypedQuestion: ((String) -> Void)?

    private var strokes: [DrawnStroke] = []
    private var canvasPanels: [DrawCanvasPanel] = []
    private var toolbarPanel: NSPanel?
    private var keyMonitor: Any?
    private var fadeTask: Task<Void, Never>?

    func toggle() {
        isActive ? end() : begin()
    }

    func begin() {
        fadeTask?.cancel()
        fadeTask = nil
        endPanels()
        strokes = []
        strokeCount = 0
        questionText = ""
        isActive = true
        for screen in NSScreen.screens {
            let panel = DrawCanvasPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.isOpaque = false
            // A faint wash says "you're drawing now" and gives the panel
            // pixels to catch the mouse with.
            panel.backgroundColor = NSColor.black.withAlphaComponent(0.04)
            panel.hasShadow = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            panel.isExcludedFromWindowsMenu = true
            // Never let AppKit hide/re-show these on app (de)activation, and
            // never free them behind our back — teardown is ours alone.
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            let canvas = DrawCanvasView(frame: CGRect(origin: .zero, size: screen.frame.size))
            canvas.screenOrigin = screen.frame.origin
            // Right-click anywhere = stop drawing. Works even when the pen bar
            // never got focus (the canvas receives the mouse directly).
            canvas.onExitRequested = { [weak self] in self?.end(reason: "right-click") }
            // Safety net: a canvas that outlives draw mode removes itself on
            // the first click instead of swallowing it.
            canvas.isLive = { [weak self] in self?.isActive == true }
            canvas.onStrokeFinished = { [weak self] stroke in
                self?.strokes.append(stroke)
                self?.strokeCount = self?.strokes.count ?? 0
                self?.redrawCanvases()
            }
            panel.contentView = canvas
            panel.orderFrontRegardless()
            canvasPanels.append(panel)
        }
        showToolbar()
        installKeyMonitor()
        BrainLog.line("pen: draw mode on")
    }

    func end(reason: String = "stopped") {
        let wasActive = isActive
        fadeTask?.cancel()
        fadeTask = nil
        endPanels()
        strokes = []
        strokeCount = 0
        isActive = false
        if wasActive { BrainLog.line("pen: draw mode off (\(reason))") }
    }

    func undo() {
        guard !strokes.isEmpty else { return }
        strokes.removeLast()
        strokeCount = strokes.count
        redrawCanvases()
    }

    func clear() {
        strokes = []
        strokeCount = 0
        redrawCanvases()
    }

    func submitTypedQuestion() {
        let text = questionText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        questionText = ""
        onTypedQuestion?(text)
    }

    /// Called by the brain turn: hands over the marks, then lets the ink
    /// linger (click-through) while the answer comes, and fades it.
    func takeMarksForQuestion() -> DrawnMarks? {
        guard isActive, !strokes.isEmpty else { return nil }
        let marks = DrawnMarks(strokes: strokes)
        toolbarPanel?.orderOut(nil)
        toolbarPanel = nil
        removeKeyMonitor()
        for panel in canvasPanels {
            panel.ignoresMouseEvents = true
            panel.backgroundColor = .clear
        }
        fadeTask?.cancel()
        fadeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self, !Task.isCancelled else { return }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.6
                for panel in self.canvasPanels { panel.animator().alphaValue = 0 }
            }, completionHandler: nil)
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            self.end(reason: "faded after the question")
        }
        BrainLog.line("pen: \(marks.strokes.count) mark(s) sent with the question — \(marks.summary)")
        return marks
    }

    // MARK: Panels

    private func redrawCanvases() {
        for panel in canvasPanels {
            guard let canvas = panel.contentView as? DrawCanvasView else { continue }
            canvas.strokes = strokes
            canvas.needsDisplay = true
        }
    }

    /// Every exit path lands here: stop catching the mouse FIRST, then take
    /// the panels off screen and close them, so even a panel AppKit kept
    /// alive can never swallow another click or drag.
    private func endPanels() {
        for panel in canvasPanels {
            panel.ignoresMouseEvents = true
            panel.orderOut(nil)
            panel.close()
        }
        canvasPanels.removeAll()
        if let toolbarPanel {
            toolbarPanel.orderOut(nil)
            toolbarPanel.close()
        }
        toolbarPanel = nil
        removeKeyMonitor()
    }

    private func showToolbar() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let screen else { return }
        let size = NSSize(width: 520, height: 64)
        let frame = NSRect(
            x: screen.frame.midX - size.width / 2,
            y: NotchChatManager.notchBottomY(on: screen) - size.height - 10,
            width: size.width,
            height: size.height
        )
        let panel = DrawToolbarPanel(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        // First-mouse: when draw mode starts from the shortcut, macOS (14+)
        // may refuse to bring Clicky forward, so the pen bar isn't active —
        // without this the first click on Done only focused the bar.
        panel.contentView = FirstMouseHostingView(rootView: DrawToolbarView(manager: self))
        panel.orderFrontRegardless()
        NSApp.activate()
        panel.makeKey()
        toolbarPanel = panel
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isActive else { return event }
            if event.keyCode == 53 { // Esc
                Task { @MainActor [weak self] in self?.end(reason: "Esc") }
                return nil
            }
            if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
               event.charactersIgnoringModifiers == "z" {
                Task { @MainActor [weak self] in self?.undo() }
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }
}

// MARK: - Canvas

private final class DrawCanvasPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class DrawToolbarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Buttons in the pen bar respond to the very first click, even while the
/// bar's window isn't key.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class DrawCanvasView: NSView {
    var screenOrigin: CGPoint = .zero
    var strokes: [DrawnStroke] = []
    var onStrokeFinished: ((DrawnStroke) -> Void)?
    var onExitRequested: (() -> Void)?
    var isLive: (() -> Bool)?
    private var currentPoints: [CGPoint] = []

    override func rightMouseDown(with event: NSEvent) {
        onExitRequested?()
    }

    /// Orphan guard: if draw mode already ended, get out of the way.
    private func removeIfOrphaned() -> Bool {
        guard isLive?() == false else { return false }
        window?.ignoresMouseEvents = true
        window?.orderOut(nil)
        return true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    private func globalPoint(_ event: NSEvent) -> CGPoint {
        let local = convert(event.locationInWindow, from: nil)
        return CGPoint(x: local.x + screenOrigin.x, y: local.y + screenOrigin.y)
    }

    override func mouseDown(with event: NSEvent) {
        if removeIfOrphaned() { return }
        currentPoints = [globalPoint(event)]
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let point = globalPoint(event)
        if let last = currentPoints.last, hypot(point.x - last.x, point.y - last.y) < 1.5 { return }
        currentPoints.append(point)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        currentPoints.append(globalPoint(event))
        if currentPoints.count >= 3 {
            onStrokeFinished?(DrawnStroke(points: currentPoints))
        }
        currentPoints = []
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let shadow = NSShadow()
        shadow.shadowColor = ScreenDrawModeManager.inkColor.withAlphaComponent(0.55)
        shadow.shadowBlurRadius = 4
        shadow.shadowOffset = .zero
        shadow.set()
        ScreenDrawModeManager.inkColor.setStroke()
        for points in strokes.map(\.points) + [currentPoints] where points.count > 1 {
            let path = NSBezierPath()
            path.lineWidth = 3.5
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            let local = points.map { CGPoint(x: $0.x - screenOrigin.x, y: $0.y - screenOrigin.y) }
            path.move(to: local[0])
            // Midpoint quadratic smoothing — reads as ink, not a polyline.
            for index in 1..<local.count {
                let previous = local[index - 1]
                let middle = CGPoint(x: (previous.x + local[index].x) / 2, y: (previous.y + local[index].y) / 2)
                path.curve(to: middle, controlPoint1: previous, controlPoint2: previous)
            }
            path.line(to: local[local.count - 1])
            path.stroke()
        }
    }
}

// MARK: - Pen bar

private struct DrawToolbarView: View {
    @ObservedObject var manager: ScreenDrawModeManager
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "pencil.tip")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Color(nsColor: ScreenDrawModeManager.inkColor))
            VStack(alignment: .leading, spacing: 2) {
                TextField(
                    manager.strokeCount == 0
                        ? "Circle or underline anything, then ask…"
                        : "Ask about what you marked…",
                    text: $manager.questionText
                )
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundColor(ClickyTheme.notchTextPrimary)
                .focused($isFieldFocused)
                .onSubmit { manager.submitTypedQuestion() }
                Text("or hold Control + Option and ask · ⌘Z undo · Esc, right-click or Done to stop")
                    .font(.system(size: 10))
                    .foregroundColor(ClickyTheme.notchTextSecondary)
            }
            Spacer(minLength: 4)
            toolbarButton("arrow.uturn.backward", help: "Undo (⌘Z)") { manager.undo() }
                .disabled(manager.strokeCount == 0)
            toolbarButton("trash", help: "Clear all marks") { manager.clear() }
                .disabled(manager.strokeCount == 0)
            Button {
                manager.end(reason: "Done")
            } label: {
                Text("Done")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(Capsule().fill(Color(nsColor: ScreenDrawModeManager.inkColor)))
            }
            .buttonStyle(.plain)
            .help("Stop drawing (Esc or right-click also work)")
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(ClickyTheme.card)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(ClickyTheme.cardStroke, lineWidth: 1)
                )
        )
        .onAppear { isFieldFocused = true }
    }

    private func toolbarButton(_ systemImage: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(ClickyTheme.notchTextPrimary.opacity(0.85))
                .frame(width: 28, height: 28)
                .background(Circle().fill(HomeTheme.fill(0.08)))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
