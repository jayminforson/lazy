//
//  MainThreadStallReporter.swift
//  Clicky
//
//  M4.5d — the beachball names itself. The 2026-10-20 freeze ("blue
//  indicator stuck, cursor beachball, voice question never answered")
//  produced zero evidence: Xcode's console died with the force-quit and
//  nothing on disk said what the main thread was blocked in. This closes
//  that gap.
//
//  How it works: a background thread pings the main actor once a second
//  (a DispatchQueue.main.async block that stamps the last beat). When a
//  ping goes unanswered for >3 s, the watchdog signals the MAIN thread
//  with SIGUSR2 — the handler runs ON the blocked thread's own stack and
//  dumps it (backtrace + backtrace_symbols_fd, both async-signal-safe,
//  straight to stderr AND brain.log). SA_RESTART so the blocked call
//  resumes untouched. One report per stall episode: the report re-arms
//  only after the main thread beats again, so a 60 s stall costs one
//  dump, not sixty. If the main thread is blocked in an uninterruptible
//  Mach wait the signal is deferred until it wakes — still the exact
//  stack that was stuck, just delivered post-mortem.
//
//  M4.5e (the "freezes until I close Xcode" report) added three things:
//  ① stdout/stderr go O_NONBLOCK at start — print() writing into a full
//     Xcode console pipe used to park the MAIN thread with no timeout and
//     no escape short of quitting Xcode; now it just drops a line
//     (brain.log is the evidence channel that matters);
//  ② the stall dump writes to the pre-opened brain.log fd FIRST, stderr
//     second — a wedged stderr write inside the handler used to eat the
//     evidence before it hit disk; the handler itself is now also
//     allocation-free (pre-allocated frame buffer, StaticString banner),
//     so it can't die on a locked allocator either;
//  ③ the watchdog keeps a rolling gap trail (worst beat gap per 5 s
//     window) so the sub-3 s blocks that never trip a STALL report still
//     leave a timing trail in brain.log.
//

import Foundation
import Darwin

enum MainThreadStallReporter {

    // Signal/thread-shared state — plain memory shared across threads and
    // the signal handler, deliberately OUTSIDE the actor system
    // (nonisolated(unsafe): accesses are hand-serialized by design).
    nonisolated(unsafe) private static var mainThread: pthread_t?
    nonisolated(unsafe) fileprivate static var logFileDescriptor: Int32 = -1
    // Backtrace storage, allocated ONCE in start() before the handler is
    // installed — the signal handler must never allocate (a stall while
    // the main thread holds an allocator lock would deadlock the handler
    // before its first byte reached disk, i.e. exactly the evidence we
    // need). Reentrancy: SIGUSR2 stays blocked while its handler runs
    // (no SA_NODEFER) and the watchdog reports one episode at a time, so
    // main is the only reader/writer of this buffer.
    nonisolated(unsafe) fileprivate static var frameBuffer: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
    nonisolated(unsafe) private static var lastBeatUptime: TimeInterval = 0
    nonisolated(unsafe) private static var hasReportedStall = false
    nonisolated(unsafe) private static var isStarted = false

    // M9.3 A2 — what the MACHINE was doing at the stall instant. A stack
    // alone cannot separate "our main thread is doing expensive work" from
    // "the machine is saturated and everything is slow", and both were live
    // hypotheses for the 40–60 s freezes. The watchdog formats this into a
    // pre-allocated buffer BEFORE signalling, so the handler only ever
    // write(2)s a finished C string — it never formats, never allocates,
    // never runs a process (same discipline as frameBuffer above).
    nonisolated(unsafe) fileprivate static var contextBuffer: UnsafeMutablePointer<CChar>?
    nonisolated(unsafe) fileprivate static var contextLength = 0
    nonisolated private static let contextCapacity = 512

    // M9.3 A1 — @Published storm counter. `@Published` fires
    // `objectWillChange` on EVERY assignment, even when the value is
    // identical, so a poller that re-sets the same Bool invalidates every
    // observing view while changing nothing. Main-actor state only (the
    // sink and this both run on main) — deliberately lock-free.
    private static var publishWindowStart: TimeInterval = 0
    private static var publishCountInWindow = 0
    private static var lastPublishReport: TimeInterval = 0

    nonisolated private static let stallThresholdSeconds: TimeInterval = 3

    /// Call once at launch, from the main thread.
    static func start() {
        guard !isStarted else { return }
        isStarted = true
        mainThread = pthread_self()
        // Pre-open the log so the signal handler never allocates or opens
        // anything — it may run while the main thread holds allocator locks.
        logFileDescriptor = open(BrainLog.logURL.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        // Pre-allocate the handler's backtrace buffer (M4.5e ② hardening:
        // allocation-free signal handler — see frameBuffer above).
        frameBuffer = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 64)
        // Pre-allocate the stall-context buffer too (M9.3 A2) — written by
        // the watchdog, read by the handler, never allocated at runtime.
        contextBuffer = UnsafeMutablePointer<CChar>.allocate(capacity: contextCapacity)
        contextBuffer?.initialize(repeating: 0, count: contextCapacity)
        // Console backpressure protection (M4.5e ①): from here on no
        // print()/write() to the Xcode console can block any thread.
        makeConsoleWritesNonBlocking()
        installSignalHandler()
        lastBeatUptime = ProcessInfo.processInfo.systemUptime
        startWatchdogThread()
        BrainLog.line("stall reporter: active — main-thread stack dump after \(Int(stallThresholdSeconds))s unresponsiveness")
        BrainLog.line("console non-blocking: stdout/stderr O_NONBLOCK — print() can no longer wedge the main thread")
    }

    /// M4.5e ① — mark the console descriptors non-blocking. print() goes to
    /// stdout; Xcode captures stdout+stderr in a pipe whose reader is
    /// Xcode's UI process. When that console stops draining (long sessions,
    /// thousands of lines), the pipe fills and every write(2) on it parks
    /// the calling thread — and in this app the caller is almost always the
    /// main thread, which is exactly the beachball that "never stops until
    /// I close Xcode" (closing Xcode kills the pipe reader, the write fails,
    /// the thread wakes). With O_NONBLOCK a full pipe fails immediately
    /// (EAGAIN) instead of sleeping forever; the accepted cost is that under
    /// sustained pressure console lines can be dropped or truncated —
    /// brain.log goes to a real file and is unaffected. Child processes
    /// inherit these flags, but the ones that need reliable output already
    /// get their own pipes (runCommand), and /dev/null (Finder launch)
    /// ignores O_NONBLOCK entirely.
    nonisolated private static func makeConsoleWritesNonBlocking() {
        for fd in [STDOUT_FILENO, STDERR_FILENO] {
            let flags = fcntl(fd, F_GETFL, 0)
            guard flags >= 0 else { continue }
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    /// Nonisolated so the Thread's block converts cleanly (a MainActor
    /// closure where @Sendable is expected is exactly the warning we add
    /// zero of).
    nonisolated private static func startWatchdogThread() {
        let watchdog = Thread { watchdogLoop() }
        watchdog.name = "clicky.stall-reporter"
        watchdog.qualityOfService = .utility
        watchdog.start()
    }

    // MARK: - Watchdog (background thread)

    nonisolated private static func watchdogLoop() {
        // M4.5e ③ gap trail. The gap below normally equals this loop's
        // 1.0 s sleep (the beat is stamped when the previous ping ran), so
        // any gap past 1.25 s means the main thread sat on a ping for
        // ~250 ms — the sub-3 s blocks that by design never trip a STALL
        // report yet ARE the sticky-note/notch-poll beachballs. Rolling
        // worst gap per 5 s window: one brain.log line per window only when
        // something was actually slow, so a clean run writes nothing and a
        // blocky run names itself with a number.
        let trailThreshold: TimeInterval = 1.25  // 1.0 s cadence + 0.25 s slack
        let trailWindow: TimeInterval = 5.0
        var windowStart = ProcessInfo.processInfo.systemUptime
        var windowWorstGap: TimeInterval = 0

        while true {
            Thread.sleep(forTimeInterval: 1.0)
            // Ping: on a healthy main thread this block runs within
            // milliseconds and re-stamps the beat.
            DispatchQueue.main.async { noteBeatOnMainThread() }
            let gap = ProcessInfo.processInfo.systemUptime - lastBeatUptime
            if gap > trailThreshold && gap > windowWorstGap {
                windowWorstGap = gap
            }
            let now = ProcessInfo.processInfo.systemUptime
            if now - windowStart >= trailWindow {
                if windowWorstGap > 0 {
                    let worst = String(format: "%.2f", windowWorstGap)
                    let blocked = String(format: "%.2f", windowWorstGap - 1.0)
                    var line = "⏳ gap trail: worst beat gap \(worst)s in the last 5s — ~\(blocked)s of main-thread block (healthy ≈ 1.00s)"
                    // M9.3 A2 — these sub-3 s blocks are the beachballs the
                    // user actually feels, so they get load context too. One
                    // getloadavg call (no process spawn) — the expensive ps
                    // sample is reserved for full stalls.
                    if windowWorstGap > 2.0 {
                        var loads = [Double](repeating: 0, count: 3)
                        if getloadavg(&loads, 3) == 3 {
                            line += String(format: " · load %.2f %.2f %.2f", loads[0], loads[1], loads[2])
                        }
                    }
                    BrainLog.line(line)
                }
                windowStart = now
                windowWorstGap = 0
            }
            if gap > stallThresholdSeconds {
                if !hasReportedStall {
                    hasReportedStall = true
                    let seconds = String(format: "%.1f", gap)
                    if let sinceWake = secondsSinceLastSystemWake(), sinceWake < wakeGraceSeconds {
                        // C9 — a gap that spans a sleep → wake (dark wakes
                        // included) is the machine pausing every process,
                        // not our main thread being stuck. Note it and move on.
                        BrainLog.line("⏸ beat gap of \(seconds)s right after a system wake (\(Int(sinceWake))s ago) — not a stall, no dump")
                    } else if isDebuggerAttached() {
                        // C9 — NEVER signal under a debugger: LLDB stops the
                        // whole process on SIGUSR2, so the dump itself froze
                        // the app (beachball) until Xcode was stopped —
                        // 2026-11-27 05:53 → 09:17. The STALL line stays; the
                        // debugger's own pause button gives the stack.
                        BrainLog.line("🛑 STALL: main thread unanswered for \(seconds)s — debugger attached, stack dump skipped (it would pause the whole app)")
                    } else {
                        BrainLog.line("🛑 STALL: main thread unanswered for \(seconds)s — dumping its stack (also on stderr)")
                        print("🛑 STALL: main thread unanswered for \(seconds)s — main-thread stack dump follows")
                        // M9.3 A2 — snapshot the machine FIRST (this thread is
                        // alive even though main is wedged), then signal. The
                        // handler only writes what is already formatted here.
                        captureStallContext()
                        signalMainThreadForDump()
                    }
                }
            } else if hasReportedStall {
                hasReportedStall = false  // recovered — re-arm for the next episode
            }
        }
    }

    nonisolated private static func noteBeatOnMainThread() {
        lastBeatUptime = ProcessInfo.processInfo.systemUptime
    }

    /// C9 — gaps this soon after a wake are the system's doing, not ours.
    nonisolated private static let wakeGraceSeconds: TimeInterval = 30

    /// C9 — true while a debugger (Xcode's LLDB) is attached: the kernel
    /// sets P_TRACED on the process. Checked per stall, since a debugger
    /// can attach at any time.
    nonisolated private static func isDebuggerAttached() -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return false }
        return (info.kp_proc.p_flag & P_TRACED) != 0
    }

    /// C9 — wall-clock seconds since the kernel last woke the machine
    /// (`kern.waketime`, dark wakes included); nil when unreadable.
    nonisolated private static func secondsSinceLastSystemWake() -> TimeInterval? {
        var wake = timeval()
        var size = MemoryLayout<timeval>.stride
        guard sysctlbyname("kern.waketime", &wake, &size, nil, 0) == 0, wake.tv_sec > 0 else { return nil }
        var now = timeval()
        gettimeofday(&now, nil)
        let seconds = Double(now.tv_sec - wake.tv_sec) + Double(now.tv_usec - wake.tv_usec) / 1_000_000
        return seconds >= 0 ? seconds : nil
    }

    nonisolated private static func signalMainThreadForDump() {
        guard let thread = mainThread else { return }
        pthread_kill(thread, SIGUSR2)
    }

    // MARK: - Stall context (M9.3 A2)

    /// Watchdog thread only — runs while main is wedged (that is the point).
    /// Fills the pre-formatted buffer; the signal handler later writes it
    /// verbatim with no formatting of its own.
    nonisolated private static func captureStallContext() {
        guard let buffer = contextBuffer else { return }

        // Load averages — the machine-wide saturation signal. On this
        // 8-thread i9, a 1-minute load past ~8 means the box is oversubscribed
        // and EVERY main-thread call is paying for it.
        var loads = [Double](repeating: 0, count: 3)
        let loadCount = Int(getloadavg(&loads, 3))

        // Who else wants the CPU, and how big everyone's footprint is. Once
        // per stall episode (not per beat), so healthy runs pay nothing.
        // Per-process RSS doubles as the leak signal: a growing `Lazy` row
        // is an app-side leak, which "restart fixes it" was papering over.
        var topText = "n/a"
        var ourRSS = -1
        let ourPID = getpid()
        let sample = Process()
        sample.executableURL = URL(fileURLWithPath: "/bin/ps")
        sample.arguments = ["-Ao", "pcpu=,rss=,pid=,comm="]
        let pipe = Pipe()
        sample.standardOutput = pipe
        sample.standardError = FileHandle.nullDevice
        do {
            try sample.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            sample.waitUntilExit()
            var rows: [(cpu: Double, rssKB: Int, name: String)] = []
            for rawLine in String(data: data, encoding: .utf8)?.split(separator: "\n") ?? [] {
                let parts = rawLine.split(separator: " ", omittingEmptySubsequences: true)
                guard parts.count >= 4,
                      let cpu = Double(parts[0]),
                      let rss = Int(parts[1]),
                      let pid = Int(parts[2]) else { continue }
                let name = parts[3...].joined(separator: " ")
                if pid == Int(ourPID) { ourRSS = rss }
                rows.append((cpu, rss, name))
            }
            let busiest = rows.sorted { $0.cpu > $1.cpu }.prefix(3)
            if !busiest.isEmpty {
                topText = busiest
                    .map { String(format: "%@ %.0f%% %.0fMB", $0.name, $0.cpu, Double($0.rssKB) / 1024) }
                    .joined(separator: " | ")
            }
        } catch {
            topText = "ps unavailable"
        }

        var context = "ctx: load"
        if loadCount == 3 {
            context += String(format: " %.2f %.2f %.2f", loads[0], loads[1], loads[2])
        } else {
            context += " n/a"
        }
        context += ourRSS >= 0 ? String(format: " · app rss %.0fMB", Double(ourRSS) / 1024) : " · app rss n/a"
        context += " · top: \(topText)\n"

        // Copy into the pre-allocated buffer by hand: no Swift String
        // survives into the handler, and bitPattern avoids the Int8 trap on
        // UTF-8 bytes >= 128.
        let bytes = Array(context.utf8)
        let count = min(bytes.count, contextCapacity - 1)
        for index in 0..<count {
            buffer[index] = CChar(bitPattern: bytes[index])
        }
        buffer[count] = 0
        contextLength = count
    }

    // MARK: - @Published storm counter (M9.3 A1)

    /// Main actor only (default isolation) — called from the
    /// `objectWillChange` sink, so the counter needs no lock. Reports at
    /// most once a minute so brain.log gains ~1 line/min rather than one
    /// per invalidation.
    static func notePublish() {
        let now = ProcessInfo.processInfo.systemUptime
        if publishWindowStart == 0 { publishWindowStart = now }
        publishCountInWindow += 1
        let elapsed = now - publishWindowStart
        guard elapsed >= 5 else { return }
        let rate = Double(publishCountInWindow) / elapsed
        // ≥1/s means something is republishing continuously — a healthy idle
        // app publishes ~0/s, an interaction bursts, a poller holds a floor.
        if rate >= 1.0, now - lastPublishReport >= 60 {
            lastPublishReport = now
            BrainLog.line(
                "🫀 pub storm: \(publishCountInWindow) objectWillChange in \(Int(elapsed))s "
                + "(\(String(format: "%.1f", rate))/s)"
            )
        }
        publishWindowStart = now
        publishCountInWindow = 0
    }

    // MARK: - Signal handler (runs on the main thread's own stack)

    nonisolated private static func installSignalHandler() {
        var action = sigaction()
        // A FILE-SCOPE global func reference — the only shape that converts
        // to @convention(c). Both other shapes were rejected by Sema (the
        // diagnostics DO reach -typecheck; earlier "typecheck can't see it"
        // reasoning was wrong and cost a build cycle):
        //   closure literal   { _ in dump() }  → "cannot be formed from a
        //       closure that captures context" (the literal inherits the
        //       enclosing isolation)
        //   static-method ref handleStallSignal → "can only be formed from
        //       a reference to a 'func' or a literal closure" (a member
        //       reference is not a bare func reference)
        // A global nonisolated func is context-free by construction.
        action.__sigaction_u.__sa_handler = handleStallSignal
        action.sa_flags = SA_RESTART  // the blocked call must resume untouched
        sigaction(SIGUSR2, &action, nil)
    }
}

// MARK: - Signal target (file scope: must be a bare 'func' for @convention(c))

/// Runs ON the stalled main thread — every frame above its wait point IS
/// the blocking call. Async-signal-safe calls only (backtrace /
/// backtrace_symbols_fd / write are), and NOTHING in here allocates: the
/// log fd and the backtrace buffer were pre-created at start, and the
/// banner is a StaticString (static storage) — the previous
/// `Array("…".utf8)` + `[UnsafeMutableRawPointer?]` version heap-allocated
/// twice, which would deadlock this handler if the stall happened while
/// the main thread held an allocator lock — the dump would never reach
/// disk, which is the one thing this handler exists to prevent.
nonisolated private func handleStallSignal(_ signal: Int32) {
    let banner: StaticString = "🛑 MAIN THREAD STALLED — stack at the stall point:\n"
    let bannerBytes = banner.utf8Start
    let bannerLength = banner.utf8CodeUnitCount
    guard let frames = MainThreadStallReporter.frameBuffer else {
        // start() never ran (impossible in practice — the handler is only
        // installed there) — still announce, just without frames.
        write(STDERR_FILENO, bannerBytes, bannerLength)
        return
    }
    let frameCount = backtrace(frames, 64)
    // brain.log FIRST (M4.5e ②): this handler runs on the main thread's own
    // stack, so an interruptible write to a wedged stderr pipe would block
    // INSIDE the handler forever (SA_RESTART resumes it) and the dump would
    // never reach disk — the evidence died with the console. Pre-opened log
    // fd = a real file, writes complete; stderr goes second (and is
    // non-blocking since M4.5e ①, so it can't hang here either).
    let fd = MainThreadStallReporter.logFileDescriptor
    if fd >= 0 {
        write(fd, bannerBytes, bannerLength)
        // M9.3 A2 — machine context the watchdog formatted BEFORE signalling:
        // already a finished C string, so this is a plain write (safe here).
        if let context = MainThreadStallReporter.contextBuffer,
           MainThreadStallReporter.contextLength > 0 {
            write(fd, context, MainThreadStallReporter.contextLength)
        }
        backtrace_symbols_fd(frames, frameCount, fd)
    }
    write(STDERR_FILENO, bannerBytes, bannerLength)
    backtrace_symbols_fd(frames, frameCount, STDERR_FILENO)
}
