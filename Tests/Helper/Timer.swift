import Foundation

@main enum TimerCheck {
    static func main() {
        let ticks = DispatchSemaphore(value: 0)
        let timer = LeaseTimer.start { ticks.signal() }
        defer { timer.cancel() }
        for _ in 0..<2 {
            guard ticks.wait(timeout: .now() + 5) == .success else { exit(1) }
        }
        print("PASS independent lease timer on background queue")
    }
}
