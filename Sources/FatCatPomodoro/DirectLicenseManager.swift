#if FATCAT_DIRECT
import Foundation
import Combine
import LicenseKit
import Darwin

/// Owns the direct-download license for this Mac. The Mac App Store build
/// compiles this file out entirely; StoreKit remains the only entitlement
/// source there.
@MainActor
final class DirectLicenseManager: ObservableObject {
    static let shared = DirectLicenseManager()

    enum State: Equatable {
        case unknown
        case unlicensed
        case licensed
        case revoked
        case invalid(String)
    }

    /// What Settings → License shows. Never contains the full key.
    struct DisplayInfo: Equatable {
        let keyLastFive: String
        let licenseID: String
        let deviceName: String
        let isThisMacActive: Bool
    }

    @Published private(set) var state: State = .unknown
    @Published private(set) var isLicensed = false
    @Published private(set) var isBusy = false
    @Published private(set) var info: DisplayInfo?
    @Published var lastError: String?

    let buyURL = URL(string: "https://fatcatpomodoro.asifthatworks.com/")!
    let recoverURL = URL(string: "https://fatcatpomodoro.asifthatworks.com/activate.html")!

    private let manager: LicenseManager
    private let scheme = "fatcatpomodoro"

    private init() {
        let info = Bundle.main.infoDictionary ?? [:]
        let productID = "fatcatpomodoro"
        let kid = (info["FATCLicenseKeyID"] as? String) ?? "fatc-2026-02"
        let keyString = (info["FATCLicensePublicKey"] as? String) ?? Self.developmentPublicKey
        let base = URL(string: (info["FATCLicenseAPIBaseURL"] as? String) ?? "https://api.asifthatworks.com")
            ?? URL(string: "https://api.asifthatworks.com")!
        let key = Data(base64URLEncoded: keyString) ?? Data()

        let config = LicenseConfiguration(
            baseURL: base,
            productID: productID,
            keyPrefix: "FATC",
            appMajorVersion: 1,
            publicKeys: [kid: key],
            bundleID: Bundle.main.bundleIdentifier ?? "com.fatcat.FatCatPomodoro"
        )
        self.manager = (try? LicenseManager(configuration: config))
            ?? (try! LicenseManager(configuration: config))
    }

    /// Only used if Info.plist is missing the key (e.g. a stale local build).
    /// Production builds read FATCLicensePublicKey from Info.plist.
    private static let developmentPublicKey = "cC-v2bdSBxweUpcQEAPDQHWDLeQZnt4PMXtoIJ_rEpc"

    var statusText: String {
        switch state {
        case .unknown: return "Checking…"
        case .unlicensed: return "Not activated"
        case .licensed: return "Licensed"
        case .revoked: return "This license is no longer active."
        case .invalid(let message): return message
        }
    }

    var statusColor: String {
        switch state {
        case .licensed: return "green"
        case .revoked, .invalid: return "red"
        default: return "orange"
        }
    }

    /// Refresh at launch and at most once a day. Within that window the cached,
    /// already-verified envelope is trusted without touching the network.
    /// Offline failures fall back to the cached envelope for up to 30 days, so
    /// a missing network never blocks the timer.
    func refreshIfNeeded() async {
        guard !isBusy else { return }
        if let stored = try? await manager.currentStored() {
            if let lastGood = stored.lastRefreshSucceededAt,
               Date().timeIntervalSince(lastGood) < 86_400 {
                state = .licensed
                isLicensed = true
                await updateInfo()
                return
            }
        } else {
            state = .unlicensed
            isLicensed = false
            info = nil
            return
        }
        isBusy = true
        defer { isBusy = false }
        let status = await manager.currentEntitlement()
        await apply(status)
    }

    /// The Settings "Refresh now" button — always hits the server.
    func refreshNow() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        lastError = nil
        let status = await manager.refresh()
        await apply(status)
    }

    func activate(key raw: String) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        lastError = nil
        do {
            let status = try await manager.activate(key: raw)
            await apply(status)
            if !isLicensed {
                lastError = "That key did not unlock this Mac."
            }
        } catch {
            lastError = friendly(error)
        }
    }

    func deactivate() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        lastError = nil
        do {
            try await manager.deactivate()
            state = .unlicensed
            isLicensed = false
            info = nil
        } catch {
            lastError = friendly(error)
        }
    }

    /// Handles `fatcatpomodoro://license?key=…` and `…/deactivate`.
    @discardableResult
    func handle(url: URL) -> Bool {
        guard let deep = LicenseDeepLink.parse(url, scheme: scheme) else { return false }
        switch deep {
        case .activate(let key):
            Task { await activate(key: key) }
        case .deactivate:
            Task { await deactivate() }
        case .open:
            break
        }
        return true
    }

    private func apply(_ status: LicenseStatus) async {
        switch status {
        case .active:
            state = .licensed
            isLicensed = true
            lastError = nil
        case .unlicensed, .trial:
            state = .unlicensed
            isLicensed = false
        case .revoked, .expired:
            state = .revoked
            isLicensed = false
        case .invalid(let message):
            state = .invalid(message)
            isLicensed = false
        }
        await updateInfo()
    }

    /// Rebuilds the Settings display info from the stored envelope. Only the
    /// license ID and the key's last 5 characters ever leave the Keychain.
    private func updateInfo() async {
        guard isLicensed, let stored = try? await manager.currentStored() else {
            info = nil
            return
        }
        let plainKey = stored.key.replacingOccurrences(of: "-", with: "")
        let lastFive = stored.claims.keyHint ?? String(plainKey.suffix(5))
        let installID = (try? await manager.installID()) ?? ""
        info = DisplayInfo(
            keyLastFive: lastFive,
            licenseID: stored.claims.licenseID,
            deviceName: Host.current().localizedName ?? ProcessInfo.processInfo.hostName,
            isThisMacActive: stored.claims.installID == nil || stored.claims.installID == installID
        )
    }

    private func friendly(_ error: Error) -> String {
        if let client = error as? LicenseClientError {
            switch client {
            case .http(let status, let api):
                if status == 409 { return "This key is already active on your Mac. Deactivate it in Settings → License before using it on another Mac." }
                if status == 404 { return "That key could not be found. Check it and try again." }
                if status == 410 { return "This license is no longer active." }
                if status == 429 { return "Too many attempts. Wait a minute and try again." }
                return api?.message ?? "Activation failed (\(status))."
            case .transport:
                return "Could not reach the license server. Check your connection and try again."
            case .decoding:
                return "The license server sent an unexpected response."
            }
        }
        return error.localizedDescription
    }
}
#endif
