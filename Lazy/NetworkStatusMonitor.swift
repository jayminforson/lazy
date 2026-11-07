//
//  NetworkStatusMonitor.swift
//  Lazy
//
//  M9 — cached network reachability for the offline-brain fast path. One
//  NWPathMonitor for the app's lifetime; `respond` reads `isOnline` as a
//  plain bool (zero per-turn cost — the monitor does all the waiting off
//  the critical path). A turn taken before the first callback fires reads
//  `true` and behaves exactly like today (cloud chain) — fail-toward-
//  existing-behavior by design.
//

import Foundation
import Network

final class NetworkStatusMonitor {
    static let shared = NetworkStatusMonitor()

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.yourcompany.leanring-buddy.network-monitor")

    /// Last known reachability. The path handler hops to the main actor to
    /// write it; reads are synchronous from `respond` (also main actor).
    @MainActor private(set) var isOnline = true

    /// M9.1 — fired once per true→false transition (never while online) so
    /// the offline brain can start loading its ~2GB model the instant the
    /// route dies, instead of making the first question pay the cold load.
    /// Wired from `CompanionManager.start()`; a nil hook is a no-op, so an
    /// unwired monitor behaves exactly like M9.
    @MainActor var onWentOffline: (() -> Void)?

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasOnline = self.isOnline
                self.isOnline = online
                // Only a real online→offline EDGE fires: NWPathMonitor can
                // re-report the same state (interface flaps, VPN churn) and
                // re-firing would reload a model that is already warm.
                if wasOnline, !online {
                    BrainLog.line("network: route lost — pre-warming the offline brain")
                    self.onWentOffline?()
                }
            }
        }
        monitor.start(queue: queue)
    }
}
