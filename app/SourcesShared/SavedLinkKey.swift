import CryptoKit
import Foundation

/// The key that seals `SavedLinkVault`. It never leaves this device's Keychain.
@MainActor
enum SavedLinkKey {
    private static let account = "vortx.savedLink.key.v1"
    private static var loaded: SymmetricKey?

    static func current() -> SymmetricKey? {
        if let loaded { return loaded }
        switch Keychain.confirmedString(account) {
        case .value(let text):
            if let key = BackupCrypto.keyFromBase64URL(text) { loaded = key }
            else { loaded = create() }
        case .missing:
            loaded = create()
        case .failure:
            return nil
        }
        return loaded
    }

    private static func create() -> SymmetricKey? {
        let key = BackupCrypto.newKey()
        return Keychain.set(BackupCrypto.keyToBase64URL(key), for: account) == .success ? key : nil
    }
}
