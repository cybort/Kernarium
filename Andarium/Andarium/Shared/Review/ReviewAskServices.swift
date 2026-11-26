// SPDX-License-Identifier: GPL-2.0-or-later

#if APP_REVIEW

import StoreKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// What the rating prompt asks of the system and the device, in one place a
/// test replaces. The system's own prompt is the only thing it shows; it has no
/// screen, text or button of the application's.
struct ReviewAskServices {
    /// Where the counter and the record of asking are kept.
    var persistence: any ReviewAskPersistence = ReviewAskStore()
    /// A monotonic clock, in seconds, for the counter. It is Swift's
    /// `ContinuousClock` and not `ProcessInfo.systemUptime`, a boot-time API that
    /// the privacy manifest would have to declare a reason for.
    var uptime: () -> TimeInterval = { ReviewAskServices.monotonicSeconds() }
    /// Asks the system for its rating prompt over the foreground scene. The
    /// system decides whether anything shows, and says nothing either way; the
    /// application does not look.
    var request: @MainActor () -> Void = { ReviewAskServices.requestInForegroundScene() }
    /// The scene is the foreground, active one.
    var sceneActive: @MainActor () -> Bool = { PlatformApplication.isActive }
    /// Something is presented over Home by UIKit (a sheet, an alert, the
    /// share sheet), which the model does not know of.
    var presenting: @MainActor () -> Bool = { ReviewAskServices.uikitPresenting() }
    /// How long Home stays visible before a request, and how often the counter is written.
    var settle = ReviewAskRule.settle
    var checkpoint = ReviewAskRule.checkpoint
    /// Where the scene's edges are posted.
    var center = NotificationCenter.default

    private nonisolated static let origin = ContinuousClock.now

    /// Seconds since the clock was first read: only differences mean anything.
    nonisolated static func monotonicSeconds() -> TimeInterval {
        let elapsed = ContinuousClock.now - origin
        return TimeInterval(elapsed.components.seconds) + TimeInterval(elapsed.components.attoseconds) / 1e18
    }

    @MainActor
    static func requestInForegroundScene() {
        #if os(iOS)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) else { return }
        AppStore.requestReview(in: scene)
        #elseif os(macOS)
        if let controller = NSApp?.keyWindow?.contentViewController ?? NSApp?.mainWindow?.contentViewController {
            AppStore.requestReview(in: controller)
        }
        #endif
    }

    @MainActor
    static func uikitPresenting() -> Bool {
        #if os(iOS)
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .contains { $0.rootViewController?.presentedViewController != nil }
        #elseif os(macOS)
        NSApp?.windows.contains { !($0.sheets.isEmpty) } ?? false
        #endif
    }
}

#endif
