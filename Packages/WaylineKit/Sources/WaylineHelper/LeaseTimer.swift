import Dispatch

enum LeaseTimer {
    // Daemon.main is MainActor isolated. The lease queue must never inherit it.
    static func start(_ tick: @escaping @Sendable () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "Wayline.lease"))
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler(handler: tick)
        timer.resume()
        return timer
    }
}
