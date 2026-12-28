// CLI credentials have their own service, separate from the signed app.
import Foundation
import Security

let args = CommandLine.arguments
guard args.count == 3 else { exit(1) }
let key: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "audio.beam.cli." + args[2],
    kSecAttrAccount as String: "assistant"
]
switch args[1] {
case "get":
    var query = key
    query[kSecReturnData as String] = true
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecItemNotFound { exit(2) }
    guard status == errSecSuccess, let bytes = item as? Data else { exit(1) }
    print(bytes.base64EncodedString(), terminator: "")
case "set":
    guard let line = readLine(), let bytes = Data(base64Encoded: line) else { exit(1) }
    let value = [kSecValueData as String: bytes]
    let status = SecItemUpdate(key as CFDictionary, value as CFDictionary)
    if status == errSecItemNotFound {
        let item = key.merging(value) { _, new in new }
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { exit(1) }
    } else if status != errSecSuccess { exit(1) }
case "delete":
    let status = SecItemDelete(key as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else { exit(1) }
default: exit(1)
}
