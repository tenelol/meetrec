import Dispatch
import Foundation

/// Turns termination signals into a callback so recording can be finalized instead of
/// the process dying with a half-written file. Keep the instance alive while watching.
public final class SignalWatcher: @unchecked Sendable {
    public static let terminationSignals: [Int32] = [SIGINT, SIGTERM, SIGHUP]

    private var previous: [(Int32, sig_t?)] = []
    private var sources: [DispatchSourceSignal] = []

    public init(signals: [Int32] = terminationSignals, handler: @escaping @Sendable (Int32) -> Void) {
        let queue = DispatchQueue(label: "meetrec.signals")
        for number in signals {
            // The default action must be disabled, or the process would exit before the source fires.
            previous.append((number, signal(number, SIG_IGN)))
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { handler(number) }
            source.resume()
            sources.append(source)
        }
    }

    deinit {
        for source in sources { source.cancel() }
        for (number, handler) in previous { signal(number, handler) }
    }
}
