import Foundation
import WaylineProxyService
import os

extension MacDNS {
    // A successful helper reply doesn't prove configd selected the resolver.
    // Verify via the same API as native clients, with a bounded lease wait.
    public static func verify(_ name: String) async -> Bool {
        await withCheckedContinuation { continuation in
            let pending = OSAllocatedUnfairLock<CheckedContinuation<Bool,Never>?>(initialState: continuation)
            let finish: @Sendable (Bool) -> Void = { result in
                pending.withLock { slot in
                    slot?.resume(returning: result)
                    slot = nil
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) { finish(false) }
            DispatchQueue.global().async {
                var hints = addrinfo(), result: UnsafeMutablePointer<addrinfo>?
                hints.ai_family = AF_INET
                guard getaddrinfo(name + ".", nil, &hints, &result) == 0, let result else { finish(false); return }
                defer { freeaddrinfo(result) }
                let address = result.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    $0.pointee.sin_addr.s_addr
                }
                finish(address == inet_addr("192.0.2.117"))
            }
        }
    }
}
