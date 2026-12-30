#if FATCAT_DIRECT
import Foundation
import AppKit
import Sparkle

/// Sparkle 2 updater for the direct-download build. The Mac App Store build
/// must not ship a third-party updater, so this file is compiled out entirely
/// when FATCAT_APPSTORE is defined.
///
/// Updates install without the user doing anything: Sparkle downloads them in
/// the background (SUAutomaticallyUpdate=YES) and this class installs them and
/// relaunches the app once nobody is using it. Sparkle on its own would wait for
/// the app to quit, which a menu-bar app may not do for weeks.
@MainActor
final class Updater: NSObject {
    static let shared = Updater()

    // Info.plist owns the schedule: SUEnableAutomaticChecks=YES,
    // SUScheduledCheckInterval=86400, SUAutomaticallyUpdate=YES.
    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: self,
        userDriverDelegate: nil
    )

    /// Supplied by AppDelegate: true when a relaunch would interrupt nothing.
    var canRelaunch: () -> Bool = { false }
    /// Runs right before the relaunch, to save state that is otherwise in-memory.
    var willRelaunch: () -> Void = {}

    /// How long the Mac must have been without input before relaunching.
    private static let requiredIdleSeconds: TimeInterval = 60
    private static let retryInterval: TimeInterval = 30

    private var installUpdate: (() -> Void)?
    private var retryTimer: Timer?

    /// Call once at launch, after setting the closures above.
    func start() {
        _ = controller
    }

    /// The user's choice, stored by Sparkle. When off, updates are still offered
    /// but nothing installs without a click.
    var installsAutomatically: Bool {
        controller.updater.automaticallyDownloadsUpdates
    }

    @objc func toggleAutomaticInstalls() {
        controller.updater.automaticallyDownloadsUpdates.toggle()
    }

    @objc func checkForUpdates() {
        // The app is LSUIElement, so Sparkle's window can otherwise open behind
        // other apps. Activate first, mirroring Mullion's updater behaviour.
        NSApp.activate(ignoringOtherApps: true)
        // Sparkle ignores a manual check while a downloaded update is waiting.
        if installUpdate != nil {
            if canRelaunch() || confirmInterruption() { install() }
            return
        }
        controller.checkForUpdates(nil)
    }

    private func confirmInterruption() -> Bool {
        let alert = NSAlert()
        alert.messageText = "An update is ready"
        alert.informativeText = "It installs by itself once your session is over. Installing it now restarts the app and loses the current session."
        alert.addButton(withTitle: "Wait")
        alert.addButton(withTitle: "Install Now")
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func scheduleInstall(_ handler: @escaping () -> Void) {
        installUpdate = handler
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: Self.retryInterval, repeats: true) { _ in
            MainActor.assumeIsolated { Updater.shared.installIfIdle() }
        }
        installIfIdle()
    }

    private func installIfIdle() {
        guard installUpdate != nil, installsAutomatically, canRelaunch(), Self.secondsSinceLastInput >= Self.requiredIdleSeconds else { return }
        install()
    }

    private func install() {
        guard let handler = installUpdate else { return }
        // The handler stays set: if something cancels the termination, the next
        // timer tick tries again (Sparkle allows calling it more than once).
        willRelaunch()
        handler()
    }

    private static var secondsSinceLastInput: TimeInterval {
        // kCGAnyInputEventType, which Swift does not import.
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }
}

extension Updater: SPUUpdaterDelegate {
    /// Called once an update is downloaded, verified and ready. Returning true
    /// means we install it ourselves; it still installs on quit if we never do.
    nonisolated func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        MainActor.assumeIsolated { scheduleInstall(immediateInstallHandler) }
        return true
    }
}
#endif
