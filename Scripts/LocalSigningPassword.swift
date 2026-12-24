import Foundation
import Security

// Limit all operations to the specified file keychain, including updates and deletion.
guard CommandLine.arguments.count == 3 else { exit(64) }
let path = CommandLine.arguments[1]
var keychain: SecKeychain?
guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path),
      SecKeychainOpen(path, &keychain) == errSecSuccess, let chain = keychain else { exit(1) }

let item: [CFString: Any] = [
    kSecClass: kSecClassGenericPassword,
    kSecAttrService: "local.wayline.build.release-p12",
    kSecAttrAccount: "Wayline-Release.p12"
]
var query = item
query[kSecMatchSearchList] = [chain]

switch CommandLine.arguments[2] {
case "read":
    guard isatty(STDOUT_FILENO) == 0 else { exit(64) }
    query[kSecReturnData] = true
    var value: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &value)
    if status == errSecItemNotFound { exit(2) }
    guard status == errSecSuccess, let password = value as? Data, !password.isEmpty else { exit(1) }
    FileHandle.standardOutput.write(password)
case "save":
    let password = FileHandle.standardInput.readDataToEndOfFile()
    guard !password.isEmpty else { exit(1) }
    var entry = item
    entry[kSecUseKeychain] = chain
    entry[kSecAttrLabel] = "Wayline Release P12"
    entry[kSecValueData] = password
    let status = SecItemAdd(entry as CFDictionary, nil)
    if status == errSecDuplicateItem {
        guard SecItemUpdate(query as CFDictionary, [kSecValueData: password] as CFDictionary) == errSecSuccess else { exit(1) }
    } else if status != errSecSuccess {
        exit(1)
    }
case "forget":
    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else { exit(1) }
default:
    exit(64)
}
