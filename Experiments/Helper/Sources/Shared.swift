import Foundation

let appID = "local.wayline.helperlab.app"
let helperID = "local.wayline.helperlab.xpc"
func requirement(_ id: String, _ fingerprint: String = leaf) -> String {
    "identifier \"\(id)\" and certificate leaf = H\"\(fingerprint)\""
}
@objc protocol Probe {
    func ping(_ token: Int, reply: @escaping (Int) -> Void)
    func identity(reply: @escaping (Int32, UInt32, UInt32) -> Void)
    func status(reply: @escaping (String, Int, String) -> Void)
}
