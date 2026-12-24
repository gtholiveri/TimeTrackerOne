// What a blocked app or site shows: why it's blocked, until when, and the way out.

import ManagedSettings
import ManagedSettingsUI
import UIKit

final class TTShieldConfig: ShieldConfigurationDataSource {
    private func config() -> ShieldConfiguration {
        let b = TTBlockCore.shieldBlock()
        let until = b.map { "Until \($0.end.formatted(date: .omitted, time: .shortened))." } ?? ""
        let why = b?.reason ?? "Blocked by TimeTracker."
        return ShieldConfiguration(
            backgroundBlurStyle: .systemThickMaterial,
            title: ShieldConfiguration.Label(text: "Not now", color: .label),
            subtitle: ShieldConfiguration.Label(text: "\(why)\n\(until)", color: .secondaryLabel),
            primaryButtonLabel: ShieldConfiguration.Label(text: "OK", color: .white),
            primaryButtonBackgroundColor: .systemBlue,
            secondaryButtonLabel: ShieldConfiguration.Label(text: "Override…", color: .systemBlue))
    }

    override func configuration(shielding application: Application) -> ShieldConfiguration { config() }
    override func configuration(shielding application: Application, in category: ActivityCategory) -> ShieldConfiguration { config() }
    override func configuration(shielding webDomain: WebDomain) -> ShieldConfiguration { config() }
    override func configuration(shielding webDomain: WebDomain, in category: ActivityCategory) -> ShieldConfiguration { config() }
}
