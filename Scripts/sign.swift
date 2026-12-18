import Foundation
import CryptoKit
import Security
let query:[String:Any] = [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:"LumaReleaseEd25519",kSecAttrAccount as String:"stable"]
var item:CFTypeRef?
var get = query
get[kSecReturnData as String] = true
let status = SecItemCopyMatching(get as CFDictionary,&item)
let key:Curve25519.Signing.PrivateKey
if status == errSecItemNotFound && CommandLine.arguments.last == "init" {
 key = .init()
 var add = query
 add[kSecValueData as String] = key.rawRepresentation
 precondition(SecItemAdd(add as CFDictionary,nil)==errSecSuccess)
} else {
 precondition(status == errSecSuccess)
 key = try .init(rawRepresentation:item as! Data)
}
if CommandLine.arguments.last == "init" {print(key.publicKey.rawRepresentation.base64EncodedString())}
else {
 let data = try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]))
 let sig = try key.signature(for:data)
 precondition(key.publicKey.isValidSignature(sig,for:data))
 print("{\"payload\":\"\(data.base64EncodedString())\",\"signature\":\"\(sig.base64EncodedString())\"}")
}
