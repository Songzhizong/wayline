import Darwin
import Foundation
import MachO
import WaylineProxyService

/// Called under the supervisor gate after all network leases have ended.
/// The client controls neither the path nor the signing requirement.
enum CoreUpdate {
    static func install(_ image: Data) throws {
        try ServiceFiles.verifyCore()
        let target = HelperIdentity.coreExecutable
        let stage = target + ".update"
        // A crash on either side of RENAME_SWAP leaves a complete executable
        // at the normal path. Discard only our private scratch name on retry.
        if unlink(stage) != 0 && errno != ENOENT { throw HelperFailure.service }
        let fd = open(stage, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HelperFailure.service }
        var discard = true
        defer { if discard { unlink(stage) } }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: image)
        try file.synchronize()
        try file.close()

        let pin = try HelperIdentity.requirement(client: false, core: true)
        let hashes = try ServiceFiles.verifiedHashes(at: URL(fileURLWithPath: stage), requirement: pin)
        #if arch(arm64)
        let cpu = CPU_TYPE_ARM64
        #else
        let cpu = CPU_TYPE_X86_64
        #endif
        var native = false
        guard macho_for_each_slice(stage, { header, _, _, _ in
            if header.pointee.cputype == cpu && header.pointee.filetype == MH_EXECUTE { native = true }
        }) == 0, native else { throw HelperFailure.version }

        guard chmod(stage, 0o755) == 0,
              renamex_np(stage, target, UInt32(RENAME_SWAP)) == 0 else { throw HelperFailure.service }
        do {
            try ServiceFiles.requireInstalledCore()
            guard try ServiceFiles.verifiedHashes(at: URL(fileURLWithPath: target), requirement: pin) == hashes
            else { throw HelperFailure.identity }
        } catch {
            if renamex_np(stage, target, UInt32(RENAME_SWAP)) != 0 {
                discard = false
                throw HelperFailure.recovery
            }
            throw error
        }
    }
}
