import Foundation
import PortlyCore
import Security

/// Where the Talvo link is remembered on this Mac: the server address in the
/// defaults, the device token in the keychain. Nothing of it is in the
/// repository or in `config.json`, so a public build ships with no link at all.
enum TalvoCredentials {
    static let serverKey = "talvoServerURL"
    /// Each app keeps an item of its own: reading the other's would make the
    /// keychain ask for permission at every launch.
    private static var service: String { service(for: .current) }
    private static let account = "device-token"

    private static func service(for variant: PortlyVariant) -> String {
        variant.isRemote ? "dev.portly.remote.talvo" : "dev.portly.talvo"
    }

    /// The other Portly on this Mac: the local app seen from the remote
    /// variant, and the reverse.
    static var sibling: PortlyVariant {
        PortlyVariant.current.isRemote ? .local : .remote
    }

    /// The Talvo server the other Portly is linked to, read from its
    /// preferences. Nil when it has no link.
    static var siblingServerURL: URL? {
        UserDefaults(suiteName: sibling.bundleIdentifier)?
            .string(forKey: serverKey)
            .flatMap(TalvoClient.normalizedBaseURL)
    }

    /// The other Portly's device token. Its keychain item belongs to that
    /// app, so macOS asks before handing it over: only ever read because the
    /// user asked for the link to be copied. Blocks while macOS asks.
    static func readSiblingToken() -> String? {
        readToken(service: service(for: sibling))
    }

    static var serverURL: URL? {
        get {
            UserDefaults.standard.string(forKey: serverKey).flatMap(TalvoClient.normalizedBaseURL)
        }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue.absoluteString, forKey: serverKey)
            } else {
                UserDefaults.standard.removeObject(forKey: serverKey)
            }
        }
    }

    /// The device token, or nil when none was saved. Portly's own item, so
    /// reading it never prompts.
    static func readToken() -> String? {
        readToken(service: service)
    }

    private static func readToken(service: String) -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8), !token.isEmpty
        else { return nil }
        return token
    }

    @discardableResult
    static func saveToken(_ token: String) -> Bool {
        let data = Data(token.utf8)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        let update: [CFString: Any] = [kSecValueData: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var item = query
        item[kSecValueData] = data
        item[kSecAttrLabel] = "Portly Studio · Talvo"
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func deleteToken() {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
