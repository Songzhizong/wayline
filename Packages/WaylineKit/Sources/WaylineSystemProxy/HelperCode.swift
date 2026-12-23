import WaylineProxyService
import Foundation
import MachO.dyld.utils
import Security

enum HelperCode {
    static func verify(installed: URL, bundled: URL, requirement: String) throws {
        var pin: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &pin) == errSecSuccess,
              let pin else { throw HelperFailure.identity }
        let expected = try verifiedHashes(at: bundled, requirement: pin)
        let actual: Set<Data>
        do {
            actual = try verifiedHashes(at: installed, requirement: pin)
        } catch HelperFailure.identity {
            try verifyPublisher(at: installed, requirement: requirement)
            throw HelperFailure.identity
        }
        guard actual == expected else {
            throw HelperFailure.version
        }
    }

    static func verifyPublisher(at url: URL, requirement: String) throws {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else {
            throw HelperFailure.identity
        }
        func check(_ requirement: String) throws -> OSStatus {
            var pin: SecRequirement?
            guard SecRequirementCreateWithString(requirement as CFString, [], &pin) == errSecSuccess,
                  let pin else { throw HelperFailure.identity }
            let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
            return SecStaticCodeCheckValidity(code, flags, pin)
        }
        let status = try check(requirement)
        if status == errSecSuccess { return }
        // Classify only an intact, certificate-signed Wayline Helper. This
        // diagnostic check never authorizes a connection or installation.
        if status == errSecCSReqFailed,
           try check("identifier \"\(HelperIdentity.label)\" and certificate leaf[subject.CN] exists") == errSecSuccess {
            throw RetiredServiceError.differentSigner
        }
        throw HelperFailure.identity
    }

    // Each signed CodeDirectory covers one slice, including its architecture and entitlements.
    // A new CMS signature from the same certificate leaves these hashes unchanged.
    private static func verifiedHashes(at url: URL, requirement: SecRequirement) throws -> Set<Data> {
        var hashes = Set<Data>()
        var valid = true
        let result = macho_for_each_slice(url.path) { _, offset, _, stop in
            let attributes = [kSecCodeAttributeUniversalFileOffset as String: offset] as CFDictionary
            var code: SecStaticCode?
            var info: CFDictionary?
            guard SecStaticCodeCreateWithPathAndAttributes(url as CFURL, [], attributes, &code) == errSecSuccess,
                  let code,
                  SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess,
                  SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
                  let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
                  !hash.isEmpty, hashes.insert(hash).inserted else {
                valid = false
                stop.pointee = true
                return
            }
        }
        guard result == 0, valid, !hashes.isEmpty else { throw HelperFailure.identity }
        return hashes
    }
}
