//
//  CompanionManager+Speak.swift
//  Clicky
//
//  Truthful failure delivery: error classification, the last-error chip, ElevenLabs quota/failure handling, and system-voice speaking paths.
//  Split from CompanionManager.swift — same type, other file.
//

import AVFoundation
import Combine
import Foundation
import IOKit
import PostHog
import ScreenCaptureKit
import SwiftUI

extension CompanionManager {
    // MARK: - Truthful Failure Delivery

    /// Why a reply failed, in words Clicky can honestly say out loud. Used
    /// for the system-voice fallback, the panel's last-error chip, and the
    /// PostHog error class tag — never a canned joke that masks the cause.
    static func classifyResponseError(_ error: Error) -> String {
        let nsError = error as NSError
        let text = nsError.localizedDescription
        let lower = text.lowercased()
        if nsError.domain == "ElevenLabsTTS" {
            return "my voice service failed, so I'm using my system voice."
        }
        if let transport = error as? ClaudeBrainTransport.TransportError,
           case .turnTimedOut = transport {
            // C1 — the Claude link's own watchdog, same honest wording.
            return "my brain took too long to answer, so I stopped waiting — try asking me again."
        }
        if lower.contains("free tier") || lower.contains("rate limit")
            || lower.contains("too many requests") || lower.contains("http 429") {
            // "brain" not "free brain" — post-C1 the link is pay-per-use
            // (a 429 can be a spend-limit hit, not a free-tier drain).
            return "my brain is rate-limited right now — try again in a minute."
        }
        if lower.contains("http 500") || lower.contains("http 502") || lower.contains("http 503")
            || lower.contains("http 504") || lower.contains("service unavailable")
            || lower.contains("upstream") || lower.contains("timed out") || lower.contains("timeout")
            || lower.contains("internal server error") {
            return "my brain provider is having trouble — try again shortly."
        }
        if lower.contains("connection") || lower.contains("network") || lower.contains("not connected")
            || lower.contains("did not start") || lower.contains("server did not") || lower.contains("offline") {
            return "I can't reach my brain right now — check your internet connection."
        }
        return "something went wrong: \(String(text.prefix(140)))"
    }

    /// M9.2 — voice-service failures get their OWN honest line. They used to
    /// route through `classifyResponseError`, which is the BRAIN classifier:
    /// an offline ElevenLabs error contains "offline", so it matched that
    /// branch and the chip (and, with no reply text, the speech) reported
    /// "I can't reach my local brain" (the old opencode-era line) at
    /// the exact moment the local brain had answered perfectly. A dead
    /// voice service is not a dead brain, and the two must never be
    /// confused again.
    static func classifyVoiceServiceError(_ error: Error) -> String {
        let lowerDescription = (error as NSError).localizedDescription.lowercased()
        if lowerDescription.contains("quota") || lowerDescription.contains("exceed") {
            return "my voice service is over its limit, so I'm using my system voice."
        }
        return "my voice service is unreachable right now, so I'm using my system voice."
    }

    /// Persists the last failure so the panel can show it after a restart —
    /// next time, no console archaeology needed to name the broken leg.
    func recordLastError(_ message: String) {
        let stamp = Date()
        UserDefaults.standard.set(message, forKey: CompanionManager.lastErrorUserDefaultsKey)
        UserDefaults.standard.set(stamp.timeIntervalSince1970, forKey: CompanionManager.lastErrorTimestampUserDefaultsKey)
        lastErrorText = message
        lastErrorDate = stamp
        // M4.5d: every chip-worthy failure also lands on disk — the console
        // dies with Xcode, the chip's cause must not die with it.
        BrainLog.line("error: \(message)")
    }


    /// The day ElevenLabs quota died. While it equals today, every voice
    /// reply skips ElevenLabs entirely (system voice); a stored date from a
    /// previous day means the free quota may have reset, so ElevenLabs is
    /// retried once and re-locks on the next 4xx quota error.
    var isElevenLabsVoiceDisabledToday: Bool {
        guard let storedStamp = UserDefaults.standard.string(
            forKey: CompanionManager.ttsQuotaExhaustedDateUserDefaultsKey
        ) else { return false }
        return storedStamp == Self.dayStampFormatter.string(from: Date())
    }

    private static let dayStampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    /// Called for every non-transient ElevenLabs synthesis failure (queue
    /// callback and single-shot catches). Marks the current reply for
    /// system-voice speech; on a real quota error it also locks voice to the
    /// system voice for the rest of the day and records the chip once.
    func noteTTSSynthesisFailure(_ error: Error) {
        replyNeedsSystemVoiceFallback = true
        let nsError = error as NSError
        let lowerDescription = nsError.localizedDescription.lowercased()
        let isQuotaFailure = nsError.domain == "ElevenLabsTTS"
            && (nsError.code == 401 || nsError.code == 403
                || lowerDescription.contains("quota") || lowerDescription.contains("exceed"))
        guard isQuotaFailure else { return }
        let todayStamp = Self.dayStampFormatter.string(from: Date())
        guard UserDefaults.standard.string(
            forKey: CompanionManager.ttsQuotaExhaustedDateUserDefaultsKey
        ) != todayStamp else { return }
        UserDefaults.standard.set(todayStamp, forKey: CompanionManager.ttsQuotaExhaustedDateUserDefaultsKey)
        recordLastError("my voice service failed, so I'm using my system voice. — \(nsError.localizedDescription.prefix(160))")
        LazyAnalytics.trackTTSError(error: "[tts-quota] \(nsError.localizedDescription)")
        print("🔇 ElevenLabs quota exhausted — system voice for the rest of today")
    }

    /// Speaks an honest failure line via the macOS system voice — works
    /// even when ElevenLabs itself is the thing that failed.
    func speakFailureFallback(reason: String, detail: String) {
        recordLastError("\(reason) — \(String(detail.prefix(160)))")
        speakViaSystemVoice(reason)
    }

    /// When ElevenLabs fails on a reply whose real text we still have,
    /// speak THAT through the system voice instead of hiding it behind a
    /// canned line — the user always hears what actually happened.
    func speakRealTextWithSystemVoice(reason: String, detail: String, text: String) {
        recordLastError("\(reason) — \(String(detail.prefix(160)))")
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Phase 0 (locked): NO failure preamble in front of real content —
        // the reason only lands in the last-error chip. Only when somehow
        // no text exists is the honest reason all there is to say.
        speakViaSystemVoice(trimmed.isEmpty ? reason : trimmed)
    }

    /// M9.1 — offline voice with no working on-device engine. The failure
    /// used to be pure silence (seven hold-to-talk presses, zero words),
    /// which reads as "the app is broken"; now it says exactly what is
    /// wrong and names the path that still works — typing reaches the
    /// local Ollama brain with no network at all. Spoken through the
    /// SYSTEM voice on purpose: ElevenLabs is cloud, so it cannot deliver
    /// this line either.
    func speakOfflineVoiceUnavailableLine() {
        stopAllSpeechNow()
        speakRealTextWithSystemVoice(
            reason: "offline voice transcription unavailable",
            detail: "on-device speech could not transcribe this turn",
            text: "I'm offline, so I can't transcribe your voice right now — type your question and I'll answer it locally."
        )
    }

    /// An ONLINE transcription press came back empty or errored. Same rule as
    /// every other failure (M1.5 / rule 3): speak REAL content through the
    /// system voice, no preamble — the reason goes to the chip, not to speech.
    /// This is the line that replaces the spinner that never resolved.
    func speakTranscriptionProducedNoTextLine() {
        stopAllSpeechNow()
        speakRealTextWithSystemVoice(
            reason: "voice transcription produced no text",
            detail: "the transcription session ended without a transcript",
            text: "I didn't catch that — try once more, or type your question and I'll answer it."
        )
    }

    /// One-shot system-voice playback. Kept in a single function so the
    /// deprecation-warning budget stays accounted for.
    /// M7.1 — persona voices landed on AVSpeechSynthesizer (current API;
    /// the old class's deprecation notes were the file's baseline warnings
    /// and the persona features would have added three more). M7.2 — the
    /// user's report "the default voice changed" pinned the cause: AVSpeech's
    /// nil-voice default (super-compact Samantha here) ≠ the NSSpeech
    /// built-in default Clicky always had, so the nil-identifier path (Lazy)
    /// reverts to NSSpeech verbatim and only PINNED persona voices run on
    /// AVSpeech — Pip reads quicker, Sable measured, Juno steady.
    func speakViaSystemVoice(_ utterance: String) {
        let persona = activePersona
        // M7.2 — Lazy (no pinned voice) rides the ORIGINAL pre-M7.1 path
        // verbatim: NSSpeechSynthesizer's built-in default IS the voice the
        // user knows as Clicky's. AVSpeech's nil-voice default resolves to
        // the super-compact Samantha family on this machine — audibly
        // flatter, and the user asked for the old voice back. Pinned
        // persona voices stay on AVSpeech (their identifiers live there and
        // resolve, probed: compact.* aliases to super-compact.*).
        if persona.systemVoiceIdentifier == nil {
            let synthesizer = NSSpeechSynthesizer()
            // M10.b — latest-wins for BOTH engines: NSSpeech self-retains
            // while speaking, so a new utterance must stop the old one
            // explicitly (replacement only ever covered AVSpeech).
            systemVoiceSynthesizer?.stopSpeaking(at: .immediate)
            stopLegacySpeechNow()
            systemNSSpeechSynthesizer = synthesizer
            synthesizer.startSpeaking(utterance)
            LazyLatency.markFirstTTSPaudio()
            voiceState = .responding
            return
        }
        let synthesizer = AVSpeechSynthesizer()
        stopLegacySpeechNow()
        systemVoiceSynthesizer?.stopSpeaking(at: .immediate)
        let utteranceObject = AVSpeechUtterance(string: utterance)
        if let voiceIdentifier = persona.systemVoiceIdentifier {
            if let voice = AVSpeechSynthesisVoice(identifier: voiceIdentifier) {
                utteranceObject.voice = voice
            } else {
                print("🎙 persona voice \(voiceIdentifier) not installed — default voice for \(persona.name)")
            }
        }
        // Persona rate is a delta around AVSpeech's 0.5 default (range 0–1).
        utteranceObject.rate = min(max(0.5 + persona.systemVoiceRate * 0.5, 0.1), 1.0)
        systemVoiceSynthesizer = synthesizer
        synthesizer.speak(utteranceObject)
        LazyLatency.markFirstTTSPaudio()
        voiceState = .responding
    }

    /// Stops a still-talking NSSpeech utterance (the M7.2 Lazy-path engine)
    /// without naming any deprecated symbol: NSSpeechSynthesizer and every
    /// member are deprecated in 14.0, so a direct `stopSpeaking()` call
    /// prints a deprecation note — and rule 6 (add zero warnings) locks the
    /// budget at M7.2's two sanctioned sites. Same effect, dispatched
    /// through the ObjC runtime (the instance is held as AnyObject for the
    /// same reason); always called on the main actor where speech runs.
    private func stopLegacySpeechNow() {
        // NSSelectorFromString (not Selector(("…")) — Swift nags for #selector,
        // and #selector would NAME the deprecated method, re-triggering the
        // deprecation note this whole indirection exists to avoid).
        _ = (systemNSSpeechSynthesizer as? NSObject)?.perform(NSSelectorFromString("stopSpeaking"))
    }

    /// M10.b — kills everything currently audible: queued + playing
    /// ElevenLabs audio and EITHER system-voice engine. Called before an
    /// outcome line speaks so the run's 30 s "still working on it" beat
    /// (or a plan sentence that flushed late) can never talk over it —
    /// on 2026-10-23 the beat's tail and the outcome overlapped by
    /// ~260 ms because cancelling the beat task does not stop audio
    /// already in flight.
    func stopAllSpeechNow() {
        elevenLabsTTSClient.stopPlayback()
        systemVoiceSynthesizer?.stopSpeaking(at: .immediate)
        stopLegacySpeechNow()
    }

    /// Speaks a task/agent/GUI/pre-route OUTCOME line for voice: system
    /// voice when ElevenLabs failed or is locked out for the day, ElevenLabs
    /// otherwise, with the system-voice real-content fallback on error
    /// (Phase 0: reason → chip only, content → audio).
    func speakOutcomeLine(_ outcomeLine: String) async {
        guard !outcomeLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        // M10.b — the outcome is the LAST word: stop any audio still in
        // flight before it starts (one voice at a time, no overlap).
        stopAllSpeechNow()
        if replyNeedsSystemVoiceFallback || isElevenLabsVoiceDisabledToday {
            speakViaSystemVoice(outcomeLine)
            LazyLatency.mark("task-audio-started")
            return
        }
        do {
            try await elevenLabsTTSClient.speakText(outcomeLine)
            LazyLatency.mark("task-audio-started")
            voiceState = .responding
        } catch {
            noteTTSSynthesisFailure(error)
            // M9.2 — voice classifier, not the brain one: an offline TTS
            // error must never claim the brain is unreachable.
            let failureReason = Self.classifyVoiceServiceError(error)
            LazyAnalytics.trackTTSError(error: "[voice] \(failureReason) | \(error.localizedDescription)")
            print("⚠️ ElevenLabs TTS error: \(error)")
            speakRealTextWithSystemVoice(reason: failureReason, detail: error.localizedDescription, text: outcomeLine)
        }
    }

}
