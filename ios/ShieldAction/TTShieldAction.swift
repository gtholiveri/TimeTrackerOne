// The shield's buttons. A shield can't open an app, so "Override…" posts a
// notification that opens TimeTracker's override screen.

import ManagedSettings
import UserNotifications

final class TTShieldAction: ShieldActionDelegate {
    private func respond(_ action: ShieldAction, _ done: @escaping (ShieldActionResponse) -> Void) {
        guard action == .secondaryButtonPressed else { return done(.close) }
        TTBlockGroup.defaults.set(true, forKey: "openOverride")
        TTBlockCore.log("block", [("ev", "override_asked")])
        let content = UNMutableNotificationContent()
        content.title = "Override a block"
        content.body = "Tap to give a reason and wait it out in TimeTracker."
        content.userInfo = ["tt": "override"]
        let request = UNNotificationRequest(identifier: "tt-override", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in done(.close) }
    }

    override func handle(action: ShieldAction, for application: ApplicationToken,
                         completionHandler: @escaping (ShieldActionResponse) -> Void) {
        respond(action, completionHandler)
    }

    override func handle(action: ShieldAction, for webDomain: WebDomainToken,
                         completionHandler: @escaping (ShieldActionResponse) -> Void) {
        respond(action, completionHandler)
    }

    override func handle(action: ShieldAction, for category: ActivityCategoryToken,
                         completionHandler: @escaping (ShieldActionResponse) -> Void) {
        respond(action, completionHandler)
    }
}
