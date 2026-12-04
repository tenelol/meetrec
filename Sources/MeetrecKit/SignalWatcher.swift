import Dispatch
import Foundation
import Synchronization

/// Turns termination signals into a callback so recording can be finalized instead of
/// the process dying with a half-written file. Keep the instance alive while watching.
public final class SignalWatcher: @unchecked Sendable {
    public static let terminationSignals: [Int32] = [SIGINT, SIGTERM, SIGHUP]

    private final class Handler: Sendable {
        let current: Mutex<@Sendable (Int32) -> Void>
        init(_ handler: @escaping @Sendable (Int32) -> Void) { current = Mutex(handler) }
    }

    private var previous: [(Int32, sig_t?)] = []
    private var sources: [DispatchSourceSignal] = []
    private let handler: Handler

    /// Hands the signals to someone else without a moment in which nobody watches, and
    /// without two watchers answering the same signal: each one is delivered once, to
    /// whichever handler is installed when its turn comes.
    public func setHandler(_ handler: @escaping @Sendable (Int32) -> Void) {
        self.handler.current.withLock { $0 = handler }
    }

    public init(signals: [Int32] = terminationSignals, handler: @escaping @Sendable (Int32) -> Void) {
        let box = Handler(handler)
        self.handler = box
        let queue = DispatchQueue(label: "meetrec.signals")
        for number in signals {
            // The default action must be disabled, or the process would exit before the source fires.
            previous.append((number, signal(number, SIG_IGN)))
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { box.current.withLock { $0 }(number) }
            source.resume()
            sources.append(source)
        }
    }

    deinit {
        for source in sources { source.cancel() }
        for (number, handler) in previous { signal(number, handler) }
    }
}
