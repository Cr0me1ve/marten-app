import Foundation
import Security

let martenTunService = "app.marten.client.vpn-helper"
let martenTunProtocolVersion = 2
private let martenTunTeam: String? = {
    var runningCode: SecCode?
    var staticCode: SecStaticCode?
    var signingInfo: CFDictionary?
    let flags = SecCSFlags(rawValue: 0)
    guard SecCodeCopySelf(flags, &runningCode) == errSecSuccess, let runningCode,
          SecCodeCopyStaticCode(runningCode, flags, &staticCode) == errSecSuccess, let staticCode,
          SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &signingInfo) == errSecSuccess,
          let info = signingInfo as? [String: Any],
          let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
          team.utf8.count == 10,
          team.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }) else { return nil }
    return team
}()

let martenMainRequirement = martenTunTeam.map {
    "anchor apple generic and identifier \"app.marten.client\" and certificate leaf[subject.OU] = \"\($0)\""
}
let martenHelperRequirement = martenTunTeam.map {
    "anchor apple generic and identifier \"app.marten.client.tun-helper\" and certificate leaf[subject.OU] = \"\($0)\""
}

@objc(MartenTunHelperProtocol)
protocol MartenTunHelperProtocol {
    func status(withReply reply: @escaping (Int, String) -> Void)
    func openTun(_ settings: Data, lease: String, withReply reply: @escaping (FileHandle?, String?) -> Void)
    func closeTun(_ lease: String, withReply reply: @escaping (Bool) -> Void)
    func armProtection(withReply reply: @escaping (Bool) -> Void)
    func protectionState(withReply reply: @escaping (Int) -> Void)
    func releaseProtection(withReply reply: @escaping (Bool) -> Void)
    func transportSocket(_ family: Int32, type: Int32, withReply reply: @escaping (FileHandle?) -> Void)
    func reclaimOrphanedTun(withReply reply: @escaping (Bool) -> Void)
}
