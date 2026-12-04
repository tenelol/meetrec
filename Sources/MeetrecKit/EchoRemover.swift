import Accelerate

/// Removes from the microphone signal what it picked up of the loudspeakers.
///
/// Without headphones the microphone hears the other side of the call a second time. The
/// system audio track is exactly what was played, so the part of the microphone signal that
/// can be predicted from it is the echo. Per 20 seconds of audio and per frequency, a short
/// filter is fitted (least squares) that turns the system audio into what the microphone
/// heard of it; that prediction is subtracted, what is left of it is attenuated, and frames
/// that held little besides echo become digital silence.
///
/// Where the fit explains nothing (headphones, or the other side was silent) the signal
/// passes through untouched: subtracting a prediction of noise would add sound, not remove it.
///
/// A loudspeaker that plays late (Bluetooth) is followed: how far the microphone lags behind
/// the system audio is estimated per block, up to about 0.75 s.
///
/// Works on 16 kHz mono and keeps a few blocks in memory, whatever the length of the audio.
public final class EchoRemover {
    public static let sampleRate = 16_000.0
    static let frameLength = 512
    static let hop = 256
    static let bins = frameLength / 2 + 1
    /// Filter length in frames: 16 x 16 ms covers the reverberation of an ordinary room.
    static let taps = 16
    /// Frames per block (20 s). The echo path is assumed constant over three blocks.
    static let blockFrames = 1250
    /// The longest delay of the loudspeaker that is looked for, in frames (0.77 s).
    static let maximumDelay = 48
    /// System frames kept in front of each block: the filter's reach plus the delay.
    static let lead = taps - 1 + maximumDelay
    /// The echo must be predictable to at least this degree (dB) before anything is removed.
    static let minimumEchoReduction: Float = 3
    /// Echo assumed to remain after subtraction, as a share of the predicted echo's power.
    static let residualEcho: Float = 1
    /// A frame is kept when what is left of it has at least this share of the echo's power.
    /// (Both values were chosen on the simulated calls of scripts/quality-eval.py: lower
    /// ones let fragments of the other side through, higher ones cut into the local voice
    /// while both sides talk.)
    static let gateRatio: Float = 0.35

    /// Whether any echo was found and removed so far.
    public private(set) var removedEcho = false

    private struct Block {
        var frames = 0
        /// Microphone spectra, `frames` rows of `bins`.
        var yr: [Float] = [], yi: [Float] = []
        /// System spectra with the `lead` frames before the block in front.
        var xr: [Float], xi: [Float]
        /// Power of the system audio per frame, with the `lead` frames before the block in front.
        var power: [Float]
        /// By how many frames the loudspeaker lags, as assumed for this block's statistics.
        var delay = 0
        /// Whether the block's own audio showed that delay (otherwise it was carried over).
        var delayMeasured = false
        /// Rows of `xr` to skip so that row `taps - 1` is the system frame heard in frame 0.
        var base: Int { EchoRemover.maximumDelay - delay }
        /// Normal equations of the fit, per bin: R is taps x taps, P has taps entries.
        var rr: [Double] = [], ri: [Double] = [], pr: [Double] = [], pi: [Double] = []

        init(tailReal: [Float], tailImaginary: [Float], tailPower: [Float]) {
            xr = tailReal
            xi = tailImaginary
            power = tailPower
        }

        /// Power of the system frame that is heard in `frame`.
        func heardPower(_ frame: Int) -> Float { power[frame + EchoRemover.lead - delay] }
    }

    private let forward: OpaquePointer
    private let inverse: OpaquePointer
    private let window: [Float]
    private var microphonePending: [Float]
    private var systemPending: [Float]
    private var current: Block
    /// The last blocks whose statistics are known; the oldest is the next to be written out.
    private var waiting: [Block] = []
    private var previousStatistics: Block?
    private var delay = 0
    private var previousRemovedEcho = false
    /// The last block had enough of the other side to judge by, and showed no echo.
    private var judgedWithoutEcho = false
    private var overlap = [Float](repeating: 0, count: hop)
    private var received = 0
    private var emitted = 0
    private var skipped = 0
    private var finished = false

    public init() {
        forward = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(Self.frameLength), .FORWARD)!
        inverse = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(Self.frameLength), .INVERSE)!
        // Square root of a Hann window: applied before and after, overlapping frames add up to 1.
        window = (0..<Self.frameLength).map { Float(sin(Double.pi * Double($0) / Double(Self.frameLength))) }
        // The first frame is centred on the start of the audio.
        microphonePending = [Float](repeating: 0, count: Self.hop)
        systemPending = microphonePending
        let tail = [Float](repeating: 0, count: Self.lead * Self.bins)
        current = Block(tailReal: tail, tailImaginary: tail, tailPower: .init(repeating: 0, count: Self.lead))
    }

    deinit {
        vDSP_DFT_DestroySetup(forward)
        vDSP_DFT_DestroySetup(inverse)
    }

    /// Takes the next samples of both signals (equally many) and returns the cleaned
    /// microphone samples that are ready. Output lags behind input by up to two blocks.
    public func process(microphone: [Float], system: [Float]) -> [Float] {
        precondition(microphone.count == system.count, "both signals must advance together")
        precondition(!finished, "process after finish")
        received += microphone.count
        // A sample that is not a number would spread through every sum of its block.
        microphonePending += microphone.map { $0.isFinite ? $0 : 0 }
        systemPending += system.map { $0.isFinite ? $0 : 0 }
        var output: [Float] = []
        analyzePending(into: &output)
        emitted += output.count
        return output
    }

    /// Returns everything still held back. In total exactly as many samples come out as went in.
    public func finish() -> [Float] {
        guard !finished else { return [] }
        finished = true
        // Enough silence for the last samples to be covered by two frames.
        microphonePending += [Float](repeating: 0, count: Self.frameLength)
        systemPending += [Float](repeating: 0, count: Self.frameLength)
        var output: [Float] = []
        analyzePending(into: &output)
        if current.frames > 0 { close(&output) }
        while !waiting.isEmpty { writeOldest(into: &output) }
        let missing = received - emitted
        if output.count > missing { output.removeLast(output.count - missing) }
        emitted += output.count
        return output
    }

    // MARK: - Analysis

    private func analyzePending(into output: inout [Float]) {
        var offset = 0
        var real = [Float](repeating: 0, count: Self.frameLength)
        let zeros = [Float](repeating: 0, count: Self.frameLength)
        var outReal = zeros, outImaginary = zeros
        while microphonePending.count - offset >= Self.frameLength {
            for (pending, isMicrophone) in [(microphonePending, true), (systemPending, false)] {
                pending.withUnsafeBufferPointer { vDSP_vmul($0.baseAddress! + offset, 1, window, 1, &real, 1, vDSP_Length(Self.frameLength)) }
                vDSP_DFT_Execute(forward, real, zeros, &outReal, &outImaginary)
                if isMicrophone {
                    current.yr += outReal[0..<Self.bins]
                    current.yi += outImaginary[0..<Self.bins]
                } else {
                    current.xr += outReal[0..<Self.bins]
                    current.xi += outImaginary[0..<Self.bins]
                    var power: Float = 0
                    for bin in 0..<Self.bins { power += outReal[bin] * outReal[bin] + outImaginary[bin] * outImaginary[bin] }
                    current.power.append(power)
                }
            }
            current.frames += 1
            offset += Self.hop
            if current.frames == Self.blockFrames { close(&output) }
        }
        microphonePending.removeFirst(offset)
        systemPending.removeFirst(offset)
    }

    /// The current block is complete: compute its statistics and start the next one.
    private func close(_ output: inout [Float]) {
        current.delayMeasured = estimateDelay(from: current)
        current.delay = delay
        computeStatistics(&current)
        // The delay often only becomes clear with more audio; a block that is still held
        // back and could not tell its own gets the better estimate too. One that measured
        // its delay keeps it: the output device may have changed in between.
        for index in waiting.indices where !waiting[index].delayMeasured && waiting[index].delay != delay {
            waiting[index].delay = delay
            computeStatistics(&waiting[index])
        }
        let from = current.frames * Self.bins
        let next = Block(tailReal: Array(current.xr[from...]), tailImaginary: Array(current.xi[from...]), tailPower: Array(current.power[current.frames...]))
        waiting.append(current)
        current = next
        // A block is written once the one after it is known.
        if waiting.count == 2 { writeOldest(into: &output) }
    }

    /// Updates `delay`: the shift at which the system audio, frame by frame and with its
    /// phase, reappears in the microphone. Only an echo does that; a voice in the room is
    /// unrelated to the system audio at every shift, however regularly the two take turns.
    /// Without a clear answer (headphones, silence, a short last block) the delay stays.
    /// Returns whether this block gave an answer of its own.
    private func estimateDelay(from block: Block) -> Bool {
        let frames = block.frames, bins = Self.bins
        guard frames >= 200 else { return false }
        // A few frames of system audio can line up with the microphone by chance.
        let loudest = block.power.max() ?? 0
        guard loudest > 0, block.power.count(where: { $0 > loudest * 1e-3 }) >= 60 else { return false }
        // A sample of the band where speech has its energy is enough to find the shift.
        let probes = Array(stride(from: 8, to: 200, by: 6))
        // Double: the product of two small energies must not underflow to 0/0.
        var microphoneEnergy = [Double](repeating: 0, count: probes.count)
        for frame in 0..<frames {
            for (slot, bin) in probes.enumerated() {
                let index = frame * bins + bin
                microphoneEnergy[slot] += Double(block.yr[index] * block.yr[index] + block.yi[index] * block.yi[index])
            }
        }
        var scores = [Double](repeating: 0, count: Self.maximumDelay + 1)
        for candidate in 0...Self.maximumDelay {
            var score = 0.0
            for (slot, bin) in probes.enumerated() where microphoneEnergy[slot] > 0 {
                var real = 0.0, imaginary = 0.0, systemEnergy = 0.0
                for frame in 0..<frames {
                    let x = (frame + Self.lead - candidate) * bins + bin, y = frame * bins + bin
                    let xr = block.xr[x], xi = block.xi[x]
                    // conj(x) * y
                    real += Double(xr * block.yr[y] + xi * block.yi[y])
                    imaginary += Double(xr * block.yi[y] - xi * block.yr[y])
                    systemEnergy += Double(xr * xr + xi * xi)
                }
                let denominator = systemEnergy * microphoneEnergy[slot]
                if denominator > 0 { score += (real * real + imaginary * imaginary) / denominator }
            }
            scores[candidate] = score.isFinite ? score / Double(probes.count) : 0
        }
        // Unrelated signals give about 1/frames at every shift.
        let typical = scores.sorted()[scores.count / 2]
        guard let best = scores.indices.max(by: { scores[$0] < scores[$1] }), scores[best] >= 0.01, scores[best] >= 5 * typical else { return false }
        // The filter starts a little before the strongest arrival.
        delay = max(best - 2, 0)
        return true
    }

    /// Fills in R (how the delayed system frames relate to each other) and P (how they
    /// relate to the microphone) for one block.
    private func computeStatistics(_ block: inout Block) {
        let bins = Self.bins, taps = Self.taps, frames = block.frames
        block.rr = [Double](repeating: 0, count: bins * taps * taps)
        block.ri = block.rr
        block.pr = [Double](repeating: 0, count: bins * taps)
        block.pi = block.pr
        // Nothing was played: there is nothing to fit, and the block is passed through.
        guard block.power.contains(where: { $0 > 0 }) else { return }
        let base = block.base

        // Row 0 of R and all of P by summing over the frames, vectorised over bins.
        var rowReal = [Float](repeating: 0, count: taps * bins), rowImaginary = rowReal
        var pReal = rowReal, pImaginary = rowReal
        block.xr.withUnsafeBufferPointer { xr in
            block.xi.withUnsafeBufferPointer { xi in
                block.yr.withUnsafeBufferPointer { yr in
                    block.yi.withUnsafeBufferPointer { yi in
                        for frame in 0..<frames {
                            let now = (frame + base + taps - 1) * bins
                            let y = frame * bins
                            for lag in 0..<taps {
                                let then = now - lag * bins
                                let out = lag * bins
                                for bin in 0..<bins {
                                    let ar = xr[now + bin], ai = xi[now + bin]
                                    let br = xr[then + bin], bi = xi[then + bin]
                                    // conj(x[t]) * x[t - lag]
                                    rowReal[out + bin] += ar * br + ai * bi
                                    rowImaginary[out + bin] += ar * bi - ai * br
                                    // conj(x[t - lag]) * y[t]
                                    pReal[out + bin] += br * yr[y + bin] + bi * yi[y + bin]
                                    pImaginary[out + bin] += br * yi[y + bin] - bi * yr[y + bin]
                                }
                            }
                        }
                    }
                }
            }
        }
        let xr = block.xr, xi = block.xi
        for bin in 0..<bins {
            for lag in 0..<taps {
                block.pr[bin * taps + lag] = Double(pReal[lag * bins + bin])
                block.pi[bin * taps + lag] = Double(pImaginary[lag * bins + bin])
                block.rr[(bin * taps) * taps + lag] = Double(rowReal[lag * bins + bin])
                block.ri[(bin * taps) * taps + lag] = Double(rowImaginary[lag * bins + bin])
            }
            // The other rows follow from the one above: the same sum, shifted by one frame.
            // R[i+1][j+1] = R[i][j] + conj(x[s-1-i]) x[s-1-j] - conj(x[e-1-i]) x[e-1-j]
            let x = { (row: Int) -> (Double, Double) in (Double(xr[(base + row) * bins + bin]), Double(xi[(base + row) * bins + bin])) }
            for i in 0..<(taps - 1) {
                for j in i..<(taps - 1) {
                    let (ar, ai) = x(taps - 2 - i), (br, bi) = x(taps - 2 - j)
                    let (cr, ci) = x(frames + taps - 2 - i), (dr, di) = x(frames + taps - 2 - j)
                    let source = (bin * taps + i) * taps + j
                    let target = (bin * taps + i + 1) * taps + j + 1
                    block.rr[target] = block.rr[source] + (ar * br + ai * bi) - (cr * dr + ci * di)
                    block.ri[target] = block.ri[source] + (ar * bi - ai * br) - (cr * di - ci * dr)
                }
            }
            // R is Hermitian.
            for i in 0..<taps {
                for j in 0..<i {
                    block.rr[(bin * taps + i) * taps + j] = block.rr[(bin * taps + j) * taps + i]
                    block.ri[(bin * taps + i) * taps + j] = -block.ri[(bin * taps + j) * taps + i]
                }
            }
        }
    }

    // MARK: - Removal

    /// Cleans the oldest waiting block with a filter fitted on it and its neighbours, and
    /// appends its samples to `output`.
    private func writeOldest(into output: inout [Float]) {
        let block = waiting.removeFirst()
        // Statistics can only be added up when they were taken with the same delay.
        let neighbours = [previousStatistics, block, waiting.first].compactMap { $0 }.filter { $0.delay == block.delay }
        var (er, ei) = (block.yr, block.yi)
        if let (dr, di) = predictEcho(in: block, fittedOn: neighbours) {
            removedEcho = true
            previousRemovedEcho = true
            suppress(&er, &ei, echoReal: dr, echoImaginary: di, block: block)
        } else if judgedWithoutEcho {
            previousRemovedEcho = false
        }
        synthesize(er, ei, frames: block.frames, into: &output)
        // Only the statistics are needed from here on.
        var kept = block
        kept.yr = []; kept.yi = []; kept.xr = []; kept.xi = []
        previousStatistics = kept
    }

    /// The echo in the block's microphone spectra, or nil when no echo can be told apart.
    private func predictEcho(in block: Block, fittedOn neighbours: [Block]) -> (real: [Float], imaginary: [Float])? {
        let bins = Self.bins, taps = Self.taps, frames = block.frames
        // "Audible" is relative to the loudest of these blocks, not of the whole recording:
        // one loud moment must not make a quiet speaker count as silence for the rest of it.
        let loudest = neighbours.map { $0.power.max() ?? 0 }.max() ?? 0
        let active = (0..<frames).map { block.heardPower($0) > loudest * 1e-3 && block.heardPower($0) > 0 }
        let activeFrames = active.count(where: { $0 })
        // Half a second of the other side is needed to judge a fit by. With less (a short
        // "yes"), the block is treated like the one before it.
        let judged = activeFrames >= 30
        judgedWithoutEcho = false
        // Such a short block borrows the fit of its neighbours; without enough of the other
        // side in them either, sixteen taps would be fitted to a handful of frames.
        let support = neighbours.reduce(0) { sum, neighbour in
            sum + (0..<neighbour.frames).count(where: { neighbour.heardPower($0) > loudest * 1e-3 && neighbour.heardPower($0) > 0 })
        }
        guard judged || (activeFrames > 0 && previousRemovedEcho && support >= 30) else { return nil }
        let base = block.base

        var dr = [Float](repeating: 0, count: frames * bins), di = dr
        var ar = [Double](repeating: 0, count: taps * taps), ai = ar
        var br = [Double](repeating: 0, count: taps), bi = br
        for bin in 0..<bins {
            for index in 0..<(taps * taps) {
                ar[index] = 0; ai[index] = 0
                for neighbour in neighbours where !neighbour.rr.isEmpty {
                    ar[index] += neighbour.rr[bin * taps * taps + index]
                    ai[index] += neighbour.ri[bin * taps * taps + index]
                }
            }
            for index in 0..<taps {
                br[index] = 0; bi[index] = 0
                for neighbour in neighbours where !neighbour.pr.isEmpty {
                    br[index] += neighbour.pr[bin * taps + index]
                    bi[index] += neighbour.pi[bin * taps + index]
                }
            }
            // A little weight on "no echo" keeps the fit stable where the system audio is weak.
            var trace = 0.0
            for index in 0..<taps { trace += ar[index * taps + index] }
            let load = 1e-3 * trace / Double(taps) + 1e-12
            for index in 0..<taps { ar[index * taps + index] += load }
            guard Self.solveHermitian(&ar, &ai, &br, &bi, size: taps) else { continue }
            for frame in 0..<frames {
                var sumReal: Float = 0, sumImaginary: Float = 0
                for lag in 0..<taps {
                    let row = (frame + base + taps - 1 - lag) * bins + bin
                    let wr = Float(br[lag]), wi = Float(bi[lag])
                    sumReal += wr * block.xr[row] - wi * block.xi[row]
                    sumImaginary += wr * block.xi[row] + wi * block.xr[row]
                }
                dr[frame * bins + bin] = sumReal
                di[frame * bins + bin] = sumImaginary
            }
        }

        // Is that really an echo? While the other side is audible, removing the prediction
        // must take a clear share of the microphone's power away in a good part of the frames.
        guard judged else { return (dr, di) }
        var reductions: [Float] = []
        for frame in 0..<frames where active[frame] {
            var before: Float = 0, after: Float = 0
            for index in (frame * bins)..<((frame + 1) * bins) {
                before += block.yr[index] * block.yr[index] + block.yi[index] * block.yi[index]
                let r = block.yr[index] - dr[index], i = block.yi[index] - di[index]
                after += r * r + i * i
            }
            let reduction = 10 * log10((before + 1e-20) / (after + 1e-20))
            reductions.append(reduction.isFinite ? reduction : 0)
        }
        reductions.sort()
        guard reductions[min(reductions.count - 1, reductions.count * 3 / 4)] >= Self.minimumEchoReduction else {
            judgedWithoutEcho = true
            return nil
        }
        return (dr, di)
    }

    /// Subtracts the echo, attenuates what is probably left of it, and silences the frames
    /// in which little besides echo was left.
    private func suppress(_ er: inout [Float], _ ei: inout [Float], echoReal dr: [Float], echoImaginary di: [Float], block: Block) {
        let bins = Self.bins, frames = block.frames
        var left = [Float](repeating: 0, count: frames), echo = left
        for frame in 0..<frames {
            for index in (frame * bins)..<((frame + 1) * bins) {
                let echoPower = dr[index] * dr[index] + di[index] * di[index]
                let lr = er[index] - dr[index], li = ei[index] - di[index]
                let residual = lr * lr + li * li
                // What the subtraction left is partly echo the filter could not model. Its
                // power is taken to be a share of the predicted echo's; the rest is kept.
                let gain = residual > 0 ? max(1 - Self.residualEcho * echoPower / residual, 0) : 0
                er[index] = lr * gain
                ei[index] = li * gain
                left[frame] += er[index] * er[index] + ei[index] * ei[index]
                echo[frame] += echoPower
            }
        }
        // Judged over 9 frames (about 150 ms), and a kept frame keeps its two neighbours,
        // so that the quiet start and end of a word are not cut off.
        let smoothLeft = Self.movingSum(left, width: 9), smoothEcho = Self.movingSum(echo, width: 9)
        let keep = Self.movingSum(zip(smoothLeft, smoothEcho).map { $0 > Self.gateRatio * $1 ? 1 : 0 }, width: 5)
        for frame in 0..<frames where keep[frame] == 0 {
            for index in (frame * bins)..<((frame + 1) * bins) {
                er[index] = 0
                ei[index] = 0
            }
        }
    }

    /// Back to samples: inverse transform, window, and overlap-add.
    private func synthesize(_ er: [Float], _ ei: [Float], frames: Int, into output: inout [Float]) {
        let length = Self.frameLength, bins = Self.bins
        var real = [Float](repeating: 0, count: length), imaginary = real
        var timeReal = real, timeImaginary = real
        let scale = 1 / Float(length)
        for frame in 0..<frames {
            for bin in 0..<bins {
                real[bin] = er[frame * bins + bin]
                imaginary[bin] = ei[frame * bins + bin]
            }
            // A real signal's spectrum mirrors itself.
            for bin in 1..<(bins - 1) {
                real[length - bin] = real[bin]
                imaginary[length - bin] = -imaginary[bin]
            }
            vDSP_DFT_Execute(inverse, real, imaginary, &timeReal, &timeImaginary)
            for index in 0..<Self.hop {
                let sample = overlap[index] + timeReal[index] * window[index] * scale
                // The first half frame is the padding in front of the audio.
                if skipped < Self.hop { skipped += 1 } else { output.append(sample) }
                overlap[index] = timeReal[index + Self.hop] * window[index + Self.hop] * scale
            }
        }
    }

    // MARK: - Helpers

    /// Sum over a centred window, with zeros beyond the ends.
    static func movingSum(_ values: [Float], width: Int) -> [Float] {
        let half = width / 2
        var result = [Float](repeating: 0, count: values.count)
        var sum: Float = 0
        for index in 0..<(values.count + half) {
            if index < values.count { sum += values[index] }
            if index - width >= 0 { sum -= values[index - width] }
            if index >= half { result[index - half] = max(sum, 0) }
        }
        return result
    }

    /// Solves A x = b for a Hermitian positive definite A (Cholesky). The solution replaces
    /// b; A is overwritten. Returns false when A is not positive definite.
    static func solveHermitian(_ ar: inout [Double], _ ai: inout [Double], _ br: inout [Double], _ bi: inout [Double], size n: Int) -> Bool {
        // A = L L^H, with L stored in the lower triangle.
        for j in 0..<n {
            var diagonal = ar[j * n + j]
            for k in 0..<j { diagonal -= ar[j * n + k] * ar[j * n + k] + ai[j * n + k] * ai[j * n + k] }
            guard diagonal > 0, diagonal.isFinite else { return false }
            let pivot = diagonal.squareRoot()
            ar[j * n + j] = pivot
            ai[j * n + j] = 0
            for i in (j + 1)..<n {
                var real = ar[i * n + j], imaginary = ai[i * n + j]
                for k in 0..<j {
                    // L[i][k] * conj(L[j][k])
                    real -= ar[i * n + k] * ar[j * n + k] + ai[i * n + k] * ai[j * n + k]
                    imaginary -= ai[i * n + k] * ar[j * n + k] - ar[i * n + k] * ai[j * n + k]
                }
                ar[i * n + j] = real / pivot
                ai[i * n + j] = imaginary / pivot
            }
        }
        // L z = b
        for i in 0..<n {
            var real = br[i], imaginary = bi[i]
            for k in 0..<i {
                real -= ar[i * n + k] * br[k] - ai[i * n + k] * bi[k]
                imaginary -= ar[i * n + k] * bi[k] + ai[i * n + k] * br[k]
            }
            br[i] = real / ar[i * n + i]
            bi[i] = imaginary / ar[i * n + i]
        }
        // L^H x = z
        for i in stride(from: n - 1, through: 0, by: -1) {
            var real = br[i], imaginary = bi[i]
            for k in (i + 1)..<n {
                // conj(L[k][i]) * x[k]
                real -= ar[k * n + i] * br[k] + ai[k * n + i] * bi[k]
                imaginary -= ar[k * n + i] * bi[k] - ai[k * n + i] * br[k]
            }
            br[i] = real / ar[i * n + i]
            bi[i] = imaginary / ar[i * n + i]
        }
        return true
    }
}
