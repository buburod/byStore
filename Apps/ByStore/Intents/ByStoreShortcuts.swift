#if os(iOS)
import AppIntents
import Foundation

@available(iOS 16, *)
struct ByStoreShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ViewAppIntent(),
            phrases: ["View \(\.$app) in \(.applicationName)"],
            shortTitle: "View App",
            systemImageName: "square.grid.2x2"
        )
    }

    /// Only a composed owner may enable system donations. The OS has no read API for a
    /// donation whose identifier never returned, so that attempt remains unresolved.
    static var donationOwner: ViewAppDonationOwner {
        ViewAppDonationOwner(submit: { command, option in
            let intent = ViewAppIntent(app: ViewAppEntity(option))
            let identifier = try await IntentDonationManager.shared.donate(intent: intent)
            return ViewAppDonationReceipt(command: command, withdraw: {
                let removed = try await IntentDonationManager.shared.deleteDonations(matching: .donationIdentifier(identifier))
                guard removed.contains(identifier) else {
                    throw viewAppFailure(.unknownOutcome, command: command, phase: .cleaning, effect: .unknown)
                }
            })
        }, observe: nil)
    }
}
#endif
