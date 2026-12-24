import Foundation
import SafariServices

// Native side of TT Safari. background.js asks it {type: "settings"} and gets
// the relay and key baked into this build (TTRelayURL in Info.plist, from
// TT_RELAY_URL at build time), so the popup never needs filling in. Any other
// message gets {ok: true}.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let item = context.inputItems.first as? NSExtensionItem
        let message = item?.userInfo?[SFExtensionMessageKey] as? [String: Any]
        var answer: [String: Any] = ["ok": true]
        if message?["type"] as? String == "settings" {
            answer.merge(Self.bundledSettings()) { _, new in new }
        }
        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: answer]
        context.completeRequest(returningItems: [response], completionHandler: nil)
    }

    /// TTRelayURL is the ingest URL as the app uses it,
    /// https://<relay>/tt/ingest?key=<key>; the extension wants origin and key.
    static func bundledSettings() -> [String: String] {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "TTRelayURL") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: raw), let scheme = parts.scheme, let host = parts.host,
              let key = parts.queryItems?.first(where: { $0.name == "key" })?.value, !key.isEmpty
        else { return [:] }
        let port = parts.port.map { ":\($0)" } ?? ""
        return ["relay": "\(scheme)://\(host)\(port)", "key": key]
    }
}
