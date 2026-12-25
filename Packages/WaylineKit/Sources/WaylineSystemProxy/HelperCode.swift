import WaylineProxyService
import Foundation
import Security

enum HelperCode {
    static func verify(installed: URL, bundled: URL, requirement: String) throws {
        let expected = try ServiceFiles.verifiedHashes(at: bundled, requirement: requirement)
        let actual: Set<Data>
        do {
            actual = try ServiceFiles.verifiedHashes(at: installed, requirement: requirement)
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
}
