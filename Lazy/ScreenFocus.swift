//
//  ScreenFocus.swift
//  Clicky
//
//  S4 — "what's this?": telling the brain exactly what the user means.
//  Three signals ride along with a push-to-talk question:
//
//  ① Selected text — read at key-press from the focused element of the
//     frontmost app (Accessibility `AXSelectedText`), never via the
//     clipboard. Capped, off-main, 1 s messaging timeout.
//  ② The pointer — a red ring drawn onto the screenshot where the mouse was
//     at key-release (or where the user clicked while holding the keys).
//  ③ (S5) Pen marks live in ScreenDrawMode.swift — the drag-a-box layer
//     that used to be here was replaced by the dedicated pen mode.
//     `closeUp(of:)` below is shared with it.
//
//  The screenshots exclude Clicky's own windows, so the marks are drawn
//  onto the captured images here rather than captured from the screen.
//

import AppKit
import ApplicationServices
import ScreenCaptureKit

/// What the user pointed at for one push-to-talk question.
struct ScreenFocusContext {
    var selectedText: String?
    var selectedTextApp: String?
    /// AppKit global coordinates (bottom-left origin).
    var pointer: NSPoint?
    var highlightRect: CGRect?
    var pointerWasClicked = false
    let createdAt = Date()

    var isEmpty: Bool { selectedText == nil && pointer == nil && highlightRect == nil }
}

enum ScreenFocus {
    nonisolated static let maximumSelectedCharacters = 4_000

    // MARK: ① Selected text

    /// The text selected in the frontmost app (not Clicky), or nil.
    nonisolated static func selectedText() async -> (text: String, app: String)? {
        guard AXIsProcessTrusted() else { return nil }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return await Task.detached(priority: .userInitiated) { () -> (String, String)? in
            let systemWide = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(systemWide, 1.0)
            var appValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &appValue) == .success,
                  let appValue, CFGetTypeID(appValue) == AXUIElementGetTypeID() else { return nil }
            let app = appValue as! AXUIElement
            var pid: pid_t = 0
            AXUIElementGetPid(app, &pid)
            guard pid != ownPID else { return nil }
            AXUIElementSetMessagingTimeout(app, 1.0)
            var focusedValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focusedValue) == .success,
                  let focusedValue, CFGetTypeID(focusedValue) == AXUIElementGetTypeID() else { return nil }
            let focused = focusedValue as! AXUIElement
            var selectedValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(focused, kAXSelectedTextAttribute as CFString, &selectedValue) == .success,
                  let selected = selectedValue as? String else { return nil }
            let trimmed = selected.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let appName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "the front app"
            return (String(trimmed.prefix(maximumSelectedCharacters)), appName)
        }.value
    }

    // MARK: ②③ Marks on the screenshot

    /// Pixel position of an AppKit global point inside a capture's image,
    /// top-left origin (the space the model reasons in), or nil when the
    /// point is on another screen.
    static func imagePoint(of point: NSPoint, in capture: CompanionScreenCapture) -> CGPoint? {
        let frame = capture.displayFrame
        guard frame.contains(point) else { return nil }
        let scaleX = CGFloat(capture.screenshotWidthInPixels) / frame.width
        let scaleY = CGFloat(capture.screenshotHeightInPixels) / frame.height
        return CGPoint(x: (point.x - frame.minX) * scaleX, y: (frame.maxY - point.y) * scaleY)
    }

    /// Image-space rectangle (top-left origin) of an AppKit global rect.
    static func imageRect(of rect: CGRect, in capture: CompanionScreenCapture) -> CGRect? {
        let frame = capture.displayFrame
        let clipped = rect.intersection(frame)
        guard !clipped.isNull, clipped.width > 2, clipped.height > 2 else { return nil }
        let scaleX = CGFloat(capture.screenshotWidthInPixels) / frame.width
        let scaleY = CGFloat(capture.screenshotHeightInPixels) / frame.height
        return CGRect(
            x: (clipped.minX - frame.minX) * scaleX,
            y: (frame.maxY - clipped.maxY) * scaleY,
            width: clipped.width * scaleX,
            height: clipped.height * scaleY
        )
    }

    /// Re-encodes the capture's JPEG with the pointer ring and/or the
    /// highlight box drawn on it. Returns nil when nothing lands on it.
    static func annotatedImage(
        _ capture: CompanionScreenCapture,
        pointer: NSPoint?,
        highlight: CGRect?
    ) -> Data? {
        let pointerSpot = pointer.flatMap { imagePoint(of: $0, in: capture) }
        let boxRect = highlight.flatMap { imageRect(of: $0, in: capture) }
        guard pointerSpot != nil || boxRect != nil,
              let source = CGImageSourceCreateWithData(capture.imageData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let width = image.width
        let height = image.height
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        // CGContext is bottom-left; image-space marks are top-left.
        func flipped(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX, y: CGFloat(height) - rect.maxY, width: rect.width, height: rect.height)
        }
        if let boxRect {
            let rect = flipped(boxRect)
            context.setFillColor(NSColor.systemOrange.withAlphaComponent(0.12).cgColor)
            context.fill(rect)
            context.setStrokeColor(NSColor.systemOrange.cgColor)
            context.setLineWidth(4)
            context.stroke(rect.insetBy(dx: -2, dy: -2))
        }
        if let pointerSpot, boxRect == nil {
            let center = CGPoint(x: pointerSpot.x, y: CGFloat(height) - pointerSpot.y)
            context.setStrokeColor(NSColor.systemRed.cgColor)
            context.setLineWidth(4)
            context.strokeEllipse(in: CGRect(x: center.x - 20, y: center.y - 20, width: 40, height: 40))
            context.setFillColor(NSColor.systemRed.cgColor)
            context.fillEllipse(in: CGRect(x: center.x - 3, y: center.y - 3, width: 6, height: 6))
        }
        guard let marked = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: marked).representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }

    /// A full-resolution capture of just the highlighted area (Retina
    /// pixels, ≤1600 px on the long side) — much sharper than cropping the
    /// downscaled screenshot.
    static func closeUp(of rect: CGRect) async -> Data? {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) }),
              let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first(where: { $0.displayID == displayID }) else { return nil }
        let clipped = rect.intersection(screen.frame)
        guard clipped.width > 4, clipped.height > 4 else { return nil }
        let ownBundleIdentifier = Bundle.main.bundleIdentifier
        let ownWindows = content.windows.filter { $0.owningApplication?.bundleIdentifier == ownBundleIdentifier }
        let configuration = SCStreamConfiguration()
        // sourceRect is in the display's own points, top-left origin.
        configuration.sourceRect = CGRect(
            x: clipped.minX - screen.frame.minX,
            y: screen.frame.maxY - clipped.maxY,
            width: clipped.width,
            height: clipped.height
        )
        let scale = screen.backingScaleFactor
        var pixelWidth = clipped.width * scale
        var pixelHeight = clipped.height * scale
        let longest = max(pixelWidth, pixelHeight)
        if longest > 1600 {
            pixelWidth *= 1600 / longest
            pixelHeight *= 1600 / longest
        }
        configuration.width = max(16, Int(pixelWidth))
        configuration.height = max(16, Int(pixelHeight))
        guard let image = try? await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(display: display, excludingWindows: ownWindows),
            configuration: configuration
        ) else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.85])
    }

    // MARK: Prompt note

    static func promptNote(
        for focus: ScreenFocusContext,
        pointerImagePoint: CGPoint?,
        hasCloseUp: Bool
    ) -> String? {
        var lines: [String] = []
        if focus.highlightRect != nil {
            lines.append("the user drew a box around part of their screen while asking: it's outlined in orange on the screenshot\(hasCloseUp ? ", and the LAST image is a sharp close-up of exactly that area" : ""). \"this\", \"that\", \"here\" mean what's inside the box — explain or answer about it.")
        } else if let spot = pointerImagePoint {
            let verb = focus.pointerWasClicked ? "clicked on" : "was pointing at"
            lines.append("the user \(verb) the spot marked with a red ring on the screenshot (about x=\(Int(spot.x)), y=\(Int(spot.y)) in that image). if they say \"this\", \"that\" or \"here\", they most likely mean what's under the ring.")
        }
        if let text = focus.selectedText {
            lines.append("the user has this text selected in \(focus.selectedTextApp ?? "the front app") — their question is probably about it:\n\u{201C}\(text)\u{201D}")
        }
        return lines.isEmpty ? nil : "what the user is pointing at:\n" + lines.joined(separator: "\n")
    }
}
