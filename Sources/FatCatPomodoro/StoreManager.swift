import Foundation
import Combine

/// Direct-download entitlement source. There is no App Store build and no
/// StoreKit in this app; the only entitlement is the signed license envelope
/// verified by LicenseKit.
@MainActor
final class StoreManager: ObservableObject {
    static let shared = StoreManager()

    @Published private(set) var directLicenseActive = false
    private var directLicenseCancellable: AnyCancellable?

    var isUnlocked: Bool { directLicenseActive }

    private init() {
        directLicenseCancellable = DirectLicenseManager.shared.$isLicensed
            .receive(on: RunLoop.main)
            .sink { [weak self] licensed in
                self?.directLicenseActive = licensed
            }
        Task { @MainActor in
            await DirectLicenseManager.shared.refreshIfNeeded()
            directLicenseActive = DirectLicenseManager.shared.isLicensed
        }
    }
}
