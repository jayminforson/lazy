//
//  BuddyDictationManager.swift
//  leanring-buddy
//
//  Shared push-to-talk dictation manager for the help chat and brainstorm buddy.
//  Captures microphone audio with AVAudioEngine, routes it into the active
//  transcription provider, and hands the final draft back to the active input bar.
//

import AppKit
import AVFoundation
import Combine
import Foundation
import Speech

enum BuddyPushToTalkShortcut {
    enum ShortcutOption {
        case functionControl
        case controlOption
        case shiftControl
        case controlOptionSpace
        case shiftControlSpace

        var displayText: String {
            switch self {
            case .functionControl:
                return "fn + control"
            case .controlOption:
                return "ctrl + option"
            case .shiftControl:
                return "shift + control"
            case .controlOptionSpace:
                return "ctrl + option + space"
            case .shiftControlSpace:
                return "shift + control + space"
            }
        }

        var keyCapsuleLabels: [String] {
            switch self {
            case .functionControl:
                return ["fn", "control"]
            case .controlOption:
                return ["ctrl", "option"]
            case .shiftControl:
                return ["shift", "control"]
            case .controlOptionSpace:
                return ["ctrl", "option", "space"]
            case .shiftControlSpace:
                return ["shift", "control", "space"]
            }
        }

        fileprivate var modifierOnlyFlags: NSEvent.ModifierFlags? {
            switch self {
            case .functionControl:
                return [.function, .control]
            case .controlOption:
                return [.control, .option]
            case .shiftControl:
                return [.shift, .control]
            case .controlOptionSpace, .shiftControlSpace:
                return nil
            }
        }

        fileprivate var spaceShortcutModifierFlags: NSEvent.ModifierFlags? {
            switch self {
            case .functionControl:
                return nil
            case .controlOption:
                return nil
            case .shiftControl:
                return nil
            case .controlOptionSpace:
                return [.control, .option]
            case .shiftControlSpace:
                return [.shift, .control]
            }
        }
    }

    enum ShortcutTransition {
        case pressed(ShortcutOption)
        case released(ShortcutOption)
    }

    private enum ShortcutEventType {
        case flagsChanged
        case keyDown
        case keyUp
    }

    /// The command shortcut — the final transcript runs through the AI brain.
    static let commandShortcutOption: ShortcutOption = .controlOption
    /// The dictation shortcut — the final transcript is typed at the cursor
    /// instead of being sent to the brain. Always active, no toggle needed.
    static let dictationShortcutOption: ShortcutOption = .functionControl

    /// Every modifier-only shortcut the global monitor listens for. The
    /// space-key variants of ShortcutOption aren't wired up today, so this
    /// is exactly the command + dictation pair.
    static let activeModifierOnlyShortcutOptions: [ShortcutOption] = [
        commandShortcutOption,
        dictationShortcutOption
    ]

    static let pushToTalkKeyCode: UInt16 = 49 // Space
    static let pushToTalkDisplayText = commandShortcutOption.displayText
    static let pushToTalkTooltipText = "push to talk (\(pushToTalkDisplayText))"
    static let dictationDisplayText = dictationShortcutOption.displayText
    static let dictationTooltipText = "dictate (\(dictationDisplayText))"

    /// Pure evaluator for one raw event. Mutates `pressedShortcutOptions`
    /// (the monitor's per-chord pressed set) and returns the transitions to
    /// publish — 0, 1, or 2, since one flagsChanged frame can both release
    /// one chord and press another.
    static func shortcutTransitions(
        for eventType: CGEventType,
        keyCode: UInt16,
        modifierFlagsRawValue: UInt64,
        pressedShortcutOptions: inout Set<ShortcutOption>
    ) -> [ShortcutTransition] {
        guard let shortcutEventType = shortcutEventType(for: eventType) else { return [] }

        return shortcutTransitions(
            for: shortcutEventType,
            keyCode: keyCode,
            modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(modifierFlagsRawValue))
                .intersection(.deviceIndependentFlagsMask),
            pressedShortcutOptions: &pressedShortcutOptions
        )
    }

    private static func shortcutEventType(for eventType: CGEventType) -> ShortcutEventType? {
        switch eventType {
        case .flagsChanged:
            return .flagsChanged
        case .keyDown:
            return .keyDown
        case .keyUp:
            return .keyUp
        default:
            return nil
        }
    }

    private static func shortcutTransitions(
        for shortcutEventType: ShortcutEventType,
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        pressedShortcutOptions: inout Set<ShortcutOption>
    ) -> [ShortcutTransition] {
        if shortcutEventType == .flagsChanged {
            return modifierOnlyShortcutTransitions(
                modifierFlags: modifierFlags,
                pressedShortcutOptions: &pressedShortcutOptions
            )
        }

        return spaceKeyShortcutTransitions(
            shortcutEventType: shortcutEventType,
            keyCode: keyCode,
            modifierFlags: modifierFlags,
            pressedShortcutOptions: &pressedShortcutOptions
        )
    }

    /// Handles the modifier-only chords (ctrl+option, fn+control): a chord is
    /// pressed when its flags first become contained in the event's flags and
    /// released as soon as they stop being contained.
    private static func modifierOnlyShortcutTransitions(
        modifierFlags: NSEvent.ModifierFlags,
        pressedShortcutOptions: inout Set<ShortcutOption>
    ) -> [ShortcutTransition] {
        var matchedShortcutOptions: [ShortcutOption] = []

        for shortcutOption in activeModifierOnlyShortcutOptions {
            guard let requiredModifierFlags = shortcutOption.modifierOnlyFlags else { continue }

            if modifierFlags.contains(requiredModifierFlags) {
                matchedShortcutOptions.append(shortcutOption)
            }
        }

        // Chording both shortcuts at once (ctrl+option+fn+control) is
        // ambiguous — ignore the whole frame. The next flagsChanged as
        // fingers lift leaves exactly one chord matched, so the state
        // machine recovers.
        guard matchedShortcutOptions.count <= 1 else { return [] }

        var transitions: [ShortcutTransition] = []

        if matchedShortcutOptions.isEmpty {
            for releasedShortcutOption in pressedShortcutOptions {
                transitions.append(.released(releasedShortcutOption))
            }
            pressedShortcutOptions.removeAll()
            return transitions
        }

        for matchedShortcutOption in matchedShortcutOptions
        where !pressedShortcutOptions.contains(matchedShortcutOption) {
            pressedShortcutOptions.insert(matchedShortcutOption)
            transitions.append(.pressed(matchedShortcutOption))
        }

        return transitions
    }

    /// Handles space-key chords (ctrl+option+space etc.). No active option
    /// uses this path today — preserved for the enum's space variants.
    private static func spaceKeyShortcutTransitions(
        shortcutEventType: ShortcutEventType,
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        pressedShortcutOptions: inout Set<ShortcutOption>
    ) -> [ShortcutTransition] {
        var transitions: [ShortcutTransition] = []

        for shortcutOption in activeModifierOnlyShortcutOptions {
            guard let spaceShortcutModifierFlags = shortcutOption.spaceShortcutModifierFlags else { continue }

            let matchesModifierFlags = modifierFlags.isSuperset(of: spaceShortcutModifierFlags)

            if shortcutEventType == .keyDown
                && keyCode == pushToTalkKeyCode
                && matchesModifierFlags
                && !pressedShortcutOptions.contains(shortcutOption) {
                pressedShortcutOptions.insert(shortcutOption)
                transitions.append(.pressed(shortcutOption))
            }

            if shortcutEventType == .keyUp
                && keyCode == pushToTalkKeyCode
                && pressedShortcutOptions.contains(shortcutOption) {
                pressedShortcutOptions.remove(shortcutOption)
                transitions.append(.released(shortcutOption))
            }
        }

        return transitions
    }
}

enum BuddyDictationPermissionProblem {
    case microphoneAccessDenied
    case speechRecognitionDenied
}

private enum BuddyDictationStartSource {
    case microphoneButton
    case keyboardShortcut
}

private struct BuddyDictationDraftCallbacks {
    let updateDraftText: (String) -> Void
    let submitDraftText: (String) -> Void
}

@MainActor
final class BuddyDictationManager: NSObject, ObservableObject {
    private static let defaultFinalTranscriptFallbackDelaySeconds: TimeInterval = 2.4
    /// Fallback window when the key is released while the provider is still
    /// connecting (token + websocket + "Begin" can take 1.5–4 s): long enough
    /// to cover the connect (AssemblyAI's ready timeout is 4 s) plus the
    /// session's own finalize wait, which is rescheduled once it opens.
    private static let releasedWhileConnectingFallbackDelaySeconds: TimeInterval = 7.0
    private static let recordedAudioPowerHistoryLength = 44
    private static let recordedAudioPowerHistoryBaselineLevel: CGFloat = 0.02
    private static let recordedAudioPowerHistorySampleIntervalSeconds: TimeInterval = 0.07

    @Published private(set) var isRecordingFromMicrophoneButton = false
    @Published private(set) var isRecordingFromKeyboardShortcut = false
    @Published private(set) var isKeyboardShortcutSessionActiveOrFinalizing = false
    @Published private(set) var isFinalizingTranscript = false
    @Published private(set) var isPreparingToRecord = false
    @Published private(set) var currentAudioPowerLevel: CGFloat = 0
    @Published private(set) var recordedAudioPowerHistory = Array(
        repeating: BuddyDictationManager.recordedAudioPowerHistoryBaselineLevel,
        count: BuddyDictationManager.recordedAudioPowerHistoryLength
    )
    @Published private(set) var microphoneButtonRecordingStartedAt: Date?
    @Published private(set) var transcriptionProviderDisplayName = ""
    @Published var lastErrorMessage: String?
    /// M9.1 — fired when the OFFLINE engine cannot transcribe (on-device
    /// asset missing, speech permission denied). Wired by CompanionManager
    /// to speak one honest line asking the user to type — the failure that
    /// used to be pure silence is now a spoken answer.
    var onOfflineTranscriptionFailure: (() -> Void)?
    /// Fired when an ONLINE session (AssemblyAI) dies or comes back with no
    /// text. Wired by CompanionManager to speak one honest line — the failure
    /// that used to be pure silence is now a spoken answer, and it lands in
    /// brain.log too.
    var onOnlineTranscriptionFailure: (() -> Void)?
    @Published private(set) var currentPermissionProblem: BuddyDictationPermissionProblem?

    var isDictationInProgress: Bool {
        isPreparingToRecord || isRecordingFromMicrophoneButton || isRecordingFromKeyboardShortcut || isFinalizingTranscript
    }

    var isActivelyRecordingAudio: Bool {
        isRecordingFromMicrophoneButton || isRecordingFromKeyboardShortcut
    }

    /// True once the microphone is live for the current press. From then on
    /// the utterance is being buffered, so a key release must FINALIZE the
    /// press instead of cancelling it — even if the transcription provider is
    /// still connecting. (Cancelling here is what lost every short command
    /// spoken faster than the 1.5–4 s AssemblyAI connect: brain.log showed
    /// more voice turns ending in "no transcript arrived" than succeeding.)
    private(set) var hasStartedCapturingAudio = false
    /// Bumped by every new press. A start that is still connecting when a
    /// newer press begins compares against it and backs off, so its late
    /// success or failure can never install a session into — or tear the
    /// shared audio engine out from under — the press that replaced it.
    private var pressGeneration = 0

    var isMicrophoneButtonActivelyRecordingAudio: Bool {
        isRecordingFromMicrophoneButton
    }

    var isMicrophoneButtonSessionBusy: Bool {
        activeStartSource == .microphoneButton
            && (isPreparingToRecord || isRecordingFromMicrophoneButton || isFinalizingTranscript)
    }

    var needsInitialPermissionPrompt: Bool {
        // M9.1 — the OFFLINE engine needs the speech-recognition grant too,
        // so the check follows whichever engine this press would use.
        if effectiveTranscriptionProvider.requiresSpeechRecognitionPermission {
            return AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
                || SFSpeechRecognizer.authorizationStatus() == .notDetermined
        }

        return AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
    }

    private let defaultTranscriptionProvider: any BuddyTranscriptionProvider
    /// M9.1 — cached alongside the default so the offline choice never
    /// allocates: the session may need it at any moment, mid-reply included.
    private let offlineTranscriptionProvider: any BuddyTranscriptionProvider
    /// M9.1 — whether the session currently opening is on the offline
    /// engine, so its failures can be answered honestly (see
    /// `onOfflineTranscriptionFailure`) instead of dying silently.
    private var activeSessionUsedOfflineProvider = false
    /// M9.1 — the engine this session will actually use. Offline, cloud
    /// transcription cannot reach its server, so Apple's on-device
    /// recognizer takes over. One cached-bool read — zero cost online.
    private var effectiveTranscriptionProvider: any BuddyTranscriptionProvider {
        NetworkStatusMonitor.shared.isOnline
            ? defaultTranscriptionProvider
            : offlineTranscriptionProvider
    }
    private let audioEngine = AVAudioEngine()
    private var activeTranscriptionSession: (any BuddyStreamingTranscriptionSession)?
    /// Rotated whenever a session is created or torn down; transcript/error
    /// callbacks capture the identifier they were registered with and are
    /// ignored if it no longer matches, so a stale session can't feed text
    /// into (or cancel) the session that replaced it.
    private var activeSessionIdentifier = UUID()
    /// Audio captured before the transcription session finishes opening —
    /// the provider connect (token + websocket) can take a moment, and the
    /// microphone must start immediately. Guarded by `pendingAudioBuffersLock`
    /// because the tap callback runs on the audio thread.
    private let pendingAudioBuffersLock = NSLock()
    private var pendingAudioBuffers: [AVAudioPCMBuffer] = []
    private var pendingAudioBufferedFrameCount = 0
    /// ~6s of audio at 48kHz — bounds the buffer if the provider hangs.
    private static let maximumPendingAudioBufferedFrames = 300_000
    private var activeStartSource: BuddyDictationStartSource?
    private var draftCallbacks: BuddyDictationDraftCallbacks?
    private var draftTextBeforeCurrentDictation = ""
    private var latestRecognizedText = ""
    private var shouldAutomaticallySubmitFinalDraft = false
    private var hasFinishedCurrentDictationSession = false
    private var finalizeFallbackWorkItem: DispatchWorkItem?
    private var pendingStartRequestIdentifier = UUID()
    private var contextualKeyterms: [String] = []
    private var lastRecordedAudioPowerSampleDate = Date.distantPast
    private var activePermissionRequestTask: Task<Bool, Never>?
    /// Timestamp of the last completed permission request, used to debounce
    /// rapid follow-up requests that arrive before macOS updates its cache.
    private var lastPermissionRequestCompletedAt: Date?

    override init() {
        let defaultTranscriptionProvider = BuddyTranscriptionProviderFactory.makeDefaultProvider()
        self.defaultTranscriptionProvider = defaultTranscriptionProvider
        self.offlineTranscriptionProvider = BuddyTranscriptionProviderFactory.makeOfflineProvider()
        self.transcriptionProviderDisplayName = defaultTranscriptionProvider.displayName
        super.init()
    }

    func updateContextualKeyterms(_ contextualKeyterms: [String]) {
        self.contextualKeyterms = contextualKeyterms
    }

    func startPersistentDictationFromMicrophoneButton(
        currentDraftText: String,
        updateDraftText: @escaping (String) -> Void,
        submitDraftText: @escaping (String) -> Void
    ) async {
        await startPushToTalk(
            startSource: .microphoneButton,
            currentDraftText: currentDraftText,
            updateDraftText: updateDraftText,
            submitDraftText: submitDraftText,
            shouldAutomaticallySubmitFinalDraftOnStop: false
        )
    }

    func startPushToTalkFromKeyboardShortcut(
        currentDraftText: String,
        updateDraftText: @escaping (String) -> Void,
        submitDraftText: @escaping (String) -> Void
    ) async {
        await startPushToTalk(
            startSource: .keyboardShortcut,
            currentDraftText: currentDraftText,
            updateDraftText: updateDraftText,
            submitDraftText: submitDraftText,
            shouldAutomaticallySubmitFinalDraftOnStop: currentDraftText
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
        )
    }

    func stopPersistentDictationFromMicrophoneButton() {
        stopPushToTalk(expectedStartSource: .microphoneButton)
    }

    func stopPushToTalkFromKeyboardShortcut() {
        stopPushToTalk(expectedStartSource: .keyboardShortcut)
    }

    func cancelCurrentDictation(preserveDraftText: Bool = true) {
        pendingStartRequestIdentifier = UUID()

        guard isDictationInProgress else { return }

        finalizeFallbackWorkItem?.cancel()
        finalizeFallbackWorkItem = nil

        if preserveDraftText {
            let currentDraftText = composeDraftText(withTranscribedText: latestRecognizedText)
            draftCallbacks?.updateDraftText(currentDraftText)
        }

        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        activeTranscriptionSession?.cancel()

        resetSessionState()
    }

    /// Aborts any in-progress dictation session so a new keyboard-shortcut
    /// press starts immediately instead of being silently dropped while the
    /// old session is still preparing its provider connection or finalizing
    /// its transcript (both can take seconds).
    func interruptForNewKeyboardShortcutPress() {
        guard isDictationInProgress else { return }

        print("🎙️ BuddyDictationManager: interrupting in-progress session for new press")

        finalizeFallbackWorkItem?.cancel()
        finalizeFallbackWorkItem = nil

        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        activeTranscriptionSession?.cancel()
        activeTranscriptionSession = nil

        // resetSessionState also rotates activeSessionIdentifier, so any late
        // transcript/error callback from the aborted session is ignored.
        resetSessionState()
    }

    func requestInitialPushToTalkPermissionsIfNeeded() async {
        guard needsInitialPermissionPrompt else { return }
        guard !isDictationInProgress else { return }

        lastErrorMessage = nil
        currentPermissionProblem = nil
        isPreparingToRecord = true

        NSApplication.shared.activate(ignoringOtherApps: true)

        do {
            try await Task.sleep(for: .milliseconds(200))
        } catch {
            // If the task is cancelled while we are waiting for macOS to bring
            // the app forward, we can safely continue into the permission check.
        }

        let hasPermissions = await requestMicrophoneAndSpeechPermissionsWithoutDuplicatePrompts()
        isPreparingToRecord = false

        if hasPermissions {
            lastErrorMessage = nil
        }
    }

    private func startPushToTalk(
        startSource: BuddyDictationStartSource,
        currentDraftText: String,
        updateDraftText: @escaping (String) -> Void,
        submitDraftText: @escaping (String) -> Void,
        shouldAutomaticallySubmitFinalDraftOnStop: Bool
    ) async {
        guard !isDictationInProgress else { return }

        print("🎙️ BuddyDictationManager: start requested (\(startSource))")

        if needsInitialPermissionPrompt {
            print("🎙️ BuddyDictationManager: requesting initial permissions")
            NSApplication.shared.activate(ignoringOtherApps: true)

            do {
                try await Task.sleep(for: .milliseconds(200))
            } catch {
                // If the task is cancelled while the app is being activated,
                // we can safely continue into the permission request.
            }
        }

        let startRequestIdentifier = UUID()
        pendingStartRequestIdentifier = startRequestIdentifier
        pressGeneration += 1
        let thisPressGeneration = pressGeneration

        lastErrorMessage = nil
        currentPermissionProblem = nil
        isPreparingToRecord = true

        guard await requestMicrophoneAndSpeechPermissionsWithoutDuplicatePrompts() else {
            print("🎙️ BuddyDictationManager: permissions missing or denied")
            isPreparingToRecord = false
            return
        }
        guard !Task.isCancelled else {
            print("🎙️ BuddyDictationManager: start cancelled (shortcut released during permission check)")
            isPreparingToRecord = false
            return
        }
        guard pendingStartRequestIdentifier == startRequestIdentifier else {
            print("🎙️ BuddyDictationManager: start request superseded")
            isPreparingToRecord = false
            return
        }

        draftTextBeforeCurrentDictation = currentDraftText
        latestRecognizedText = ""
        draftCallbacks = BuddyDictationDraftCallbacks(
            updateDraftText: updateDraftText,
            submitDraftText: submitDraftText
        )
        activeStartSource = startSource
        shouldAutomaticallySubmitFinalDraft = shouldAutomaticallySubmitFinalDraftOnStop
        hasFinishedCurrentDictationSession = false
        isFinalizingTranscript = false
        isRecordingFromMicrophoneButton = startSource == .microphoneButton
        isRecordingFromKeyboardShortcut = startSource == .keyboardShortcut
        isKeyboardShortcutSessionActiveOrFinalizing = startSource == .keyboardShortcut
        currentAudioPowerLevel = 0
        recordedAudioPowerHistory = Array(
            repeating: Self.recordedAudioPowerHistoryBaselineLevel,
            count: Self.recordedAudioPowerHistoryLength
        )
        microphoneButtonRecordingStartedAt = nil
        lastRecordedAudioPowerSampleDate = .distantPast

        guard !Task.isCancelled else {
            print("🎙️ BuddyDictationManager: start cancelled (shortcut released before recording began)")
            resetSessionState()
            return
        }

        do {
            try await startRecognitionSession(pressGeneration: thisPressGeneration)
            guard !Task.isCancelled else {
                print("🎙️ BuddyDictationManager: start cancelled (shortcut released during session start)")
                audioEngine.stop()
                audioEngine.inputNode.removeTap(onBus: 0)
                activeTranscriptionSession?.cancel()
                resetSessionState()
                return
            }
            isPreparingToRecord = false
            if isFinalizingTranscript {
                // The key came up while the provider was still connecting.
                // Everything said so far was buffered and has just been
                // flushed into the session — finalize it now instead of
                // dropping the press.
                BrainLog.line("transcription: key released while the provider was connecting — finalizing the buffered utterance")
                activeTranscriptionSession?.requestFinalTranscript()
                scheduleFinalizeFallback(
                    afterSeconds: activeTranscriptionSession?.finalTranscriptFallbackDelaySeconds
                        ?? Self.defaultFinalTranscriptFallbackDelaySeconds
                )
                return
            }
            if startSource == .microphoneButton {
                microphoneButtonRecordingStartedAt = Date()
            }
            print("🎙️ BuddyDictationManager: recognition session started")
        } catch {
            guard pressGeneration == thisPressGeneration else {
                // Superseded by a newer press while connecting — that press
                // owns the engine and the session state now; touch nothing.
                print("🎙️ BuddyDictationManager: superseded start ended (\(error)) — newer press keeps the engine")
                return
            }
            if error is CancellationError || Task.isCancelled {
                // Interrupted (a new press is taking over) — quiet teardown,
                // no error chip and no spoken failure line.
                print("🎙️ BuddyDictationManager: start cancelled while the provider was connecting")
                audioEngine.stop()
                audioEngine.inputNode.removeTap(onBus: 0)
                resetSessionState()
                return
            }
            isPreparingToRecord = false
            lastErrorMessage = userFacingErrorMessage(
                from: error,
                fallback: "couldn't start voice input. try again."
            )
            // Read the effective provider fresh rather than the session flag:
            // this catch also covers a failure that happened BEFORE the
            // provider was picked (mic/engine start), where the flag would
            // still hold the previous session's answer.
            let failedOfflineEngine = effectiveTranscriptionProvider === offlineTranscriptionProvider
            let failedProviderName = failedOfflineEngine
                ? offlineTranscriptionProvider.displayName
                : defaultTranscriptionProvider.displayName
            print("❌ BuddyDictationManager: failed to start recognition session (\(failedProviderName)): \(error)")
            // M9.1 — the offline engine can fail to even open (no recognizer
            // for the locale); that press must still get a spoken answer.
            if failedOfflineEngine {
                BrainLog.line("transcription: offline engine could not open — \(error)")
                onOfflineTranscriptionFailure?()
            }
            // The microphone starts before the provider connects, so stop it
            // here — otherwise a failed connect leaves the engine running.
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
            resetSessionState()
        }
    }

    private func stopPushToTalk(expectedStartSource: BuddyDictationStartSource) {
        pendingStartRequestIdentifier = UUID()

        guard activeStartSource == expectedStartSource else {
            isPreparingToRecord = false
            return
        }
        guard !isFinalizingTranscript else { return }

        print("🎙️ BuddyDictationManager: stop requested (\(expectedStartSource))")

        isRecordingFromMicrophoneButton = false
        isRecordingFromKeyboardShortcut = false
        isFinalizingTranscript = true

        // Released while the provider is still connecting: the buffered audio
        // is flushed and finalized the moment the session opens (see
        // startPushToTalk), so the fallback must outlast the connect itself.
        let finalTranscriptFallbackDelaySeconds = activeTranscriptionSession?.finalTranscriptFallbackDelaySeconds
            ?? (hasStartedCapturingAudio
                ? Self.releasedWhileConnectingFallbackDelaySeconds
                : Self.defaultFinalTranscriptFallbackDelaySeconds)

        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        activeTranscriptionSession?.requestFinalTranscript()

        scheduleFinalizeFallback(afterSeconds: finalTranscriptFallbackDelaySeconds)
    }

    /// (Re)arms the finalize fallback: if no final transcript arrives in time,
    /// the press is finished with whatever text exists.
    private func scheduleFinalizeFallback(afterSeconds delaySeconds: TimeInterval) {
        finalizeFallbackWorkItem?.cancel()
        let shouldSubmitFinalDraftWhenFallbackTriggers = shouldAutomaticallySubmitFinalDraft
        let fallbackWorkItem = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.finishCurrentDictationSessionIfNeeded(
                    shouldSubmitFinalDraft: shouldSubmitFinalDraftWhenFallbackTriggers
                )
            }
        }
        finalizeFallbackWorkItem = fallbackWorkItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + delaySeconds,
            execute: fallbackWorkItem
        )
    }

    private func startRecognitionSession(pressGeneration startingPressGeneration: Int) async throws {
        activeTranscriptionSession?.cancel()
        activeTranscriptionSession = nil
        clearPendingAudioBuffers()

        // Start capturing audio BEFORE the provider connects (token fetch +
        // websocket handshake can take seconds): the waveform reacts
        // immediately and samples are buffered until the session is ready.
        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            self.updateAudioPowerLevel(from: buffer)
            if let activeTranscriptionSession = self.activeTranscriptionSession {
                activeTranscriptionSession.appendAudioBuffer(buffer)
            } else {
                self.bufferAudioUntilSessionIsReady(buffer)
            }
        }
        audioEngine.prepare()
        try audioEngine.start()
        hasStartedCapturingAudio = true
        LazyLatency.mark("mic-capturing")

        // M9.1 — pick the engine per PRESS, not per launch: the network can
        // drop between sessions, and a session opened on a cloud engine
        // while offline can never return a transcript.
        let sessionProvider = effectiveTranscriptionProvider
        let usedOfflineProvider = sessionProvider === offlineTranscriptionProvider
        activeSessionUsedOfflineProvider = usedOfflineProvider
        transcriptionProviderDisplayName = sessionProvider.displayName

        print("🎙️ BuddyDictationManager: opening transcription provider \(sessionProvider.displayName)")
        BrainLog.line(
            "transcription: \(usedOfflineProvider ? "offline → \(sessionProvider.displayName)" : "online → \(sessionProvider.displayName)")"
        )

        let sessionIdentifier = UUID()
        activeSessionIdentifier = sessionIdentifier

        let activeTranscriptionSession = try await sessionProvider.startStreamingSession(
            keyterms: buildTranscriptionKeyterms(),
            onTranscriptUpdate: { [weak self] transcriptText in
                Task { @MainActor in
                    guard let self, self.activeSessionIdentifier == sessionIdentifier else { return }
                    self.latestRecognizedText = transcriptText
                }
            },
            onFinalTranscriptReady: { [weak self] transcriptText in
                Task { @MainActor in
                    guard let self, self.activeSessionIdentifier == sessionIdentifier else { return }
                    self.latestRecognizedText = transcriptText

                    if self.isFinalizingTranscript {
                        self.finishCurrentDictationSessionIfNeeded(
                            shouldSubmitFinalDraft: self.shouldAutomaticallySubmitFinalDraft
                        )
                    }
                }
            },
            onError: { [weak self] error in
                Task { @MainActor in
                    guard let self, self.activeSessionIdentifier == sessionIdentifier else { return }
                    self.handleRecognitionError(error)
                }
            }
        )

        // A newer press (or a cancel) replaced this one while it was still
        // connecting. Installing this session now would overwrite the newer
        // press's session (or resurrect a cancelled one).
        guard pressGeneration == startingPressGeneration,
              activeSessionIdentifier == sessionIdentifier else {
            activeTranscriptionSession.cancel()
            throw CancellationError()
        }

        self.activeTranscriptionSession = activeTranscriptionSession
        flushPendingAudioBuffers(to: activeTranscriptionSession)
        LazyLatency.mark("provider-ready")
        print("🎙️ BuddyDictationManager: recognition session started")
    }

    /// Copies a tap buffer so it can outlive the audio callback — the engine
    /// reuses the buffer object between callbacks.
    private static func copyAudioBuffer(_ audioBuffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frameCount = Int(audioBuffer.frameLength)
        guard frameCount > 0,
              let sourceChannelData = audioBuffer.floatChannelData,
              let bufferCopy = AVAudioPCMBuffer(
                pcmFormat: audioBuffer.format,
                frameCapacity: audioBuffer.frameLength
              ) else {
            return nil
        }
        bufferCopy.frameLength = audioBuffer.frameLength
        guard let destinationChannelData = bufferCopy.floatChannelData else { return nil }
        for channelIndex in 0..<Int(audioBuffer.format.channelCount) {
            destinationChannelData[channelIndex].update(
                from: sourceChannelData[channelIndex],
                count: frameCount
            )
        }
        return bufferCopy
    }

    /// Called from the audio tap while the provider session is still opening.
    private func bufferAudioUntilSessionIsReady(_ audioBuffer: AVAudioPCMBuffer) {
        guard let bufferCopy = Self.copyAudioBuffer(audioBuffer) else { return }

        pendingAudioBuffersLock.lock()
        defer { pendingAudioBuffersLock.unlock() }

        let bufferedFrameCount = Int(bufferCopy.frameLength)
        guard pendingAudioBufferedFrameCount + bufferedFrameCount <= Self.maximumPendingAudioBufferedFrames else {
            return
        }
        pendingAudioBuffers.append(bufferCopy)
        pendingAudioBufferedFrameCount += bufferedFrameCount
    }

    /// Sends everything captured before the session was ready, in order, so
    /// no audio from the start of the utterance is lost.
    private func flushPendingAudioBuffers(to transcriptionSession: any BuddyStreamingTranscriptionSession) {
        pendingAudioBuffersLock.lock()
        let bufferedAudioBuffers = pendingAudioBuffers
        pendingAudioBuffers = []
        pendingAudioBufferedFrameCount = 0
        pendingAudioBuffersLock.unlock()

        guard !bufferedAudioBuffers.isEmpty else { return }
        print("🎙️ BuddyDictationManager: flushing \(bufferedAudioBuffers.count) buffered audio buffers")
        for audioBuffer in bufferedAudioBuffers {
            transcriptionSession.appendAudioBuffer(audioBuffer)
        }
    }

    private func clearPendingAudioBuffers() {
        pendingAudioBuffersLock.lock()
        pendingAudioBuffers = []
        pendingAudioBufferedFrameCount = 0
        pendingAudioBuffersLock.unlock()
    }

    private func handleRecognitionError(_ error: Error) {
        if hasFinishedCurrentDictationSession {
            return
        }

        if isFinalizingTranscript && !latestRecognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finishCurrentDictationSessionIfNeeded(
                shouldSubmitFinalDraft: shouldAutomaticallySubmitFinalDraft
            )
        } else {
            let failedProviderName = activeSessionUsedOfflineProvider
                ? offlineTranscriptionProvider.displayName
                : defaultTranscriptionProvider.displayName
            print("❌ Buddy dictation error (\(failedProviderName)): \(error)")
            lastErrorMessage = userFacingErrorMessage(
                from: error,
                fallback: "couldn't transcribe that. try again."
            )
            // M9.1 — an offline press that gets nowhere must not be silence:
            // say so, and point at the path that still works (typing, which
            // reaches the local Ollama brain without any network).
            if activeSessionUsedOfflineProvider {
                BrainLog.line("transcription: offline engine failed — \(error)")
                onOfflineTranscriptionFailure?()
            } else {
                // Online failures used to be a print() to the Xcode console
                // and nothing else, so brain.log stayed clean while the press
                // produced nothing — the whole failure class was invisible in
                // the evidence channel. cancelCurrentDictation() below cancels
                // the finalize fallback, so this is also the LAST chance to
                // answer the press out loud: without a line here the user got
                // a spinner and silence.
                BrainLog.line("transcription: \(failedProviderName) failed — \(error)")
                onOnlineTranscriptionFailure?()
            }
            cancelCurrentDictation(preserveDraftText: false)
        }
    }

    private func finishCurrentDictationSessionIfNeeded(shouldSubmitFinalDraft: Bool) {
        guard !hasFinishedCurrentDictationSession else { return }
        hasFinishedCurrentDictationSession = true

        finalizeFallbackWorkItem?.cancel()
        finalizeFallbackWorkItem = nil

        let finalDraftText = composeDraftText(withTranscribedText: latestRecognizedText)
        let finalTranscriptText = latestRecognizedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentDraftCallbacks = draftCallbacks
        // Captured before resetSessionState() wipes the per-session flags —
        // the empty-result report below has to name the engine that ran.
        let usedOfflineProvider = activeSessionUsedOfflineProvider
        let finishedProviderName = usedOfflineProvider
            ? offlineTranscriptionProvider.displayName
            : defaultTranscriptionProvider.displayName

        if !shouldSubmitFinalDraft && !finalDraftText.isEmpty {
            currentDraftCallbacks?.updateDraftText(finalDraftText)
        }

        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        activeTranscriptionSession?.cancel()

        resetSessionState()

        guard shouldSubmitFinalDraft else { return }
        guard !finalTranscriptText.isEmpty else {
            // A press that reached the end of its life with nothing to send
            // used to fall out of here on a bare `return`: no submit, no chip,
            // no log line — so a dead transcription session was
            // indistinguishable from an app that never answers (the reported
            // "it just loads and nothing happens"). Report it and speak the
            // honest line; brain.log names which engine came back empty.
            BrainLog.line(
                "transcription: no transcript arrived (\(finishedProviderName)) — session produced no text"
            )
            lastErrorMessage = "couldn't transcribe that. try again."
            if usedOfflineProvider {
                onOfflineTranscriptionFailure?()
            } else {
                onOnlineTranscriptionFailure?()
            }
            return
        }

        currentDraftCallbacks?.submitDraftText(finalDraftText)
    }

    private func composeDraftText(withTranscribedText transcribedText: String) -> String {
        let trimmedTranscriptText = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedTranscriptText.isEmpty else {
            return draftTextBeforeCurrentDictation
        }

        let trimmedExistingDraftText = draftTextBeforeCurrentDictation
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedExistingDraftText.isEmpty else {
            return trimmedTranscriptText
        }

        if draftTextBeforeCurrentDictation.hasSuffix(" ") || draftTextBeforeCurrentDictation.hasSuffix("\n") {
            return draftTextBeforeCurrentDictation + trimmedTranscriptText
        }

        return draftTextBeforeCurrentDictation + " " + trimmedTranscriptText
    }

    private func resetSessionState() {
        pendingStartRequestIdentifier = UUID()
        activeTranscriptionSession = nil
        hasStartedCapturingAudio = false
        // Invalidate any in-flight transcript/error callbacks from the session
        // that is being torn down.
        activeSessionIdentifier = UUID()
        clearPendingAudioBuffers()
        draftCallbacks = nil
        activeStartSource = nil
        draftTextBeforeCurrentDictation = ""
        latestRecognizedText = ""
        shouldAutomaticallySubmitFinalDraft = false
        hasFinishedCurrentDictationSession = false
        isPreparingToRecord = false
        isRecordingFromMicrophoneButton = false
        isRecordingFromKeyboardShortcut = false
        isKeyboardShortcutSessionActiveOrFinalizing = false
        isFinalizingTranscript = false
        currentAudioPowerLevel = 0
        recordedAudioPowerHistory = Array(
            repeating: Self.recordedAudioPowerHistoryBaselineLevel,
            count: Self.recordedAudioPowerHistoryLength
        )
        microphoneButtonRecordingStartedAt = nil
        lastRecordedAudioPowerSampleDate = .distantPast
    }

    private func buildTranscriptionKeyterms() -> [String] {
        let baseKeyterms = [
            "makesomething",
            "Learning Buddy",
            "Codex",
            "Claude",
            "Anthropic",
            "OpenAI",
            "SwiftUI",
            "Xcode",
            "Vercel",
            "Next.js",
            "localhost"
        ]

        let combinedKeyterms = baseKeyterms + contextualKeyterms
        var uniqueNormalizedKeyterms = Set<String>()
        var orderedKeyterms: [String] = []

        for keyterm in combinedKeyterms {
            let trimmedKeyterm = keyterm.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKeyterm.isEmpty else { continue }

            let normalizedKeyterm = trimmedKeyterm.lowercased()
            if uniqueNormalizedKeyterms.contains(normalizedKeyterm) {
                continue
            }

            uniqueNormalizedKeyterms.insert(normalizedKeyterm)
            orderedKeyterms.append(trimmedKeyterm)
        }

        return orderedKeyterms
    }

    private func updateAudioPowerLevel(from audioBuffer: AVAudioPCMBuffer) {
        guard let channelData = audioBuffer.floatChannelData else { return }

        let channelSamples = channelData[0]
        let frameCount = Int(audioBuffer.frameLength)
        guard frameCount > 0 else { return }

        var summedSquares: Float = 0
        for sampleIndex in 0..<frameCount {
            let sample = channelSamples[sampleIndex]
            summedSquares += sample * sample
        }

        let rootMeanSquare = sqrt(summedSquares / Float(frameCount))
        let boostedLevel = min(max(rootMeanSquare * 10.2, 0), 1)

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }

            let smoothedAudioPowerLevel = max(
                CGFloat(boostedLevel),
                self.currentAudioPowerLevel * 0.72
            )
            self.currentAudioPowerLevel = smoothedAudioPowerLevel

            let now = Date()
            if now.timeIntervalSince(self.lastRecordedAudioPowerSampleDate)
                >= Self.recordedAudioPowerHistorySampleIntervalSeconds {
                self.lastRecordedAudioPowerSampleDate = now
                self.appendRecordedAudioPowerSample(
                    max(CGFloat(boostedLevel), Self.recordedAudioPowerHistoryBaselineLevel)
                )
            }
        }
    }

    private func appendRecordedAudioPowerSample(_ audioPowerSample: CGFloat) {
        var updatedRecordedAudioPowerHistory = recordedAudioPowerHistory
        updatedRecordedAudioPowerHistory.append(audioPowerSample)

        if updatedRecordedAudioPowerHistory.count > Self.recordedAudioPowerHistoryLength {
            updatedRecordedAudioPowerHistory.removeFirst(
                updatedRecordedAudioPowerHistory.count - Self.recordedAudioPowerHistoryLength
            )
        }

        recordedAudioPowerHistory = updatedRecordedAudioPowerHistory
    }

    private func requestMicrophoneAndSpeechPermissionsIfNeeded() async -> Bool {
        let hasMicrophonePermission = await requestMicrophonePermissionIfNeeded()
        guard hasMicrophonePermission else {
            lastErrorMessage = "microphone permission is required for push to talk."
            return false
        }

        // M9.1 — the offline engine is the only one needing this grant, and
        // the configured default (AssemblyAI) never asks for it — so an
        // offline press must trigger the request itself.
        guard effectiveTranscriptionProvider.requiresSpeechRecognitionPermission else {
            return true
        }

        let hasSpeechRecognitionPermission = await requestSpeechRecognitionPermissionIfNeeded()
        guard hasSpeechRecognitionPermission else {
            lastErrorMessage = "speech recognition permission is required for push to talk."
            if !NetworkStatusMonitor.shared.isOnline {
                BrainLog.line("transcription: speech-recognition permission denied while offline")
                onOfflineTranscriptionFailure?()
            }
            return false
        }

        return true
    }

    /// macOS can show the microphone/speech sheet again if we accidentally fan out
    /// multiple permission requests before the first one finishes. We keep exactly
    /// one in-flight request task so rapid repeat presses all await the same result.
    ///
    /// After the task completes, we skip re-requesting for a short cooldown period
    /// so macOS has time to update its authorization cache. This prevents the
    /// permission dialog from popping up again on rapid follow-up presses.
    private func requestMicrophoneAndSpeechPermissionsWithoutDuplicatePrompts() async -> Bool {
        // If a permission request is already in-flight, reuse it.
        if let activePermissionRequestTask {
            return await activePermissionRequestTask.value
        }

        // If we just finished a permission request very recently, skip re-requesting.
        // macOS can briefly report .notDetermined even after the user tapped Allow,
        // so we trust the cached result for a short window.
        if let lastPermissionRequestCompletedAt,
           Date().timeIntervalSince(lastPermissionRequestCompletedAt) < 1.0 {
            return AVCaptureDevice.authorizationStatus(for: .audio) != .denied
                && AVCaptureDevice.authorizationStatus(for: .audio) != .restricted
        }

        let permissionRequestTask = Task { @MainActor in
            await self.requestMicrophoneAndSpeechPermissionsIfNeeded()
        }

        activePermissionRequestTask = permissionRequestTask

        let hasPermissions = await permissionRequestTask.value
        activePermissionRequestTask = nil
        lastPermissionRequestCompletedAt = Date()
        return hasPermissions
    }

    private func requestMicrophonePermissionIfNeeded() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            currentPermissionProblem = nil
            return true
        case .notDetermined:
            let isGranted = await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { isGranted in
                    continuation.resume(returning: isGranted)
                }
            }
            currentPermissionProblem = isGranted ? nil : .microphoneAccessDenied
            return isGranted
        case .denied, .restricted:
            currentPermissionProblem = .microphoneAccessDenied
            return false
        @unknown default:
            currentPermissionProblem = .microphoneAccessDenied
            return false
        }
    }

    private func requestSpeechRecognitionPermissionIfNeeded() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            currentPermissionProblem = nil
            return true
        case .notDetermined:
            let isGranted = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { authorizationStatus in
                    continuation.resume(returning: authorizationStatus == .authorized)
                }
            }
            currentPermissionProblem = isGranted ? nil : .speechRecognitionDenied
            return isGranted
        case .denied, .restricted:
            currentPermissionProblem = .speechRecognitionDenied
            return false
        @unknown default:
            currentPermissionProblem = .speechRecognitionDenied
            return false
        }
    }

    func openRelevantPrivacySettings() {
        let settingsURLString: String

        switch currentPermissionProblem {
        case .microphoneAccessDenied:
            settingsURLString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        case .speechRecognitionDenied:
            settingsURLString = "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition"
        case nil:
            settingsURLString = "x-apple.systempreferences:com.apple.preference.security"
        }

        guard let settingsURL = URL(string: settingsURLString) else { return }
        NSWorkspace.shared.open(settingsURL)
    }

    private func userFacingErrorMessage(from error: Error, fallback: String) -> String {
        if let localizedError = error as? LocalizedError,
           let errorDescription = localizedError.errorDescription?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !errorDescription.isEmpty {
            return errorDescription
        }

        let errorDescription = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if !errorDescription.isEmpty,
           errorDescription != "The operation couldn’t be completed." {
            return errorDescription
        }

        return fallback
    }
}
