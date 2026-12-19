import Accelerate
import Foundation

/// One instance per serial audio stream. Allocate work buffers before installing the tap.
public final class SpeechEnvelope {
    private let fft = vDSP_create_fftsetup(10, FFTRadix(kFFTRadix2))
    private let window: [Float]
    private let scale: Float
    private var frame = [Float](repeating: 0, count: 1024)
    private var real = [Float](repeating: 0, count: 512)
    private var imag = [Float](repeating: 0, count: 512)
    private var power = [Float](repeating: 0, count: 512)
    private var bands = [Float](repeating: 0, count: 6)
    private var noise = [Float](repeating: 0, count: 6)
    private var edges = [Int](repeating: 0, count: 7)
    private let frequencies = [90.0, 250, 500, 1000, 2000, 4000, 8000]
    private var rate = 0.0
    private var filled = 0
    private var seeded = false
    private var duration = 0.0
    public private(set) var level = 0.0
    public private(set) var gainDB = 12.0
    public var meter: Double { min(1, level * pow(10, gainDB / 20) / 0.05) }

    public init() {
        window = (0..<1024).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / 1024)) }
        scale = 0.5 / (1024 * window.reduce(Float(0)) { $0 + $1 * $1 })
    }
    deinit { if let fft { vDSP_destroy_fftsetup(fft) } }

    public func consume(_ samples: UnsafePointer<Float>, count: Int, sampleRate: Double, stride: Int = 1) -> Bool {
        guard let fft, sampleRate.isFinite, sampleRate >= 8000, stride > 0, count > 0 else { return false }
        if rate != sampleRate {
            rate = sampleRate
            for i in edges.indices { edges[i] = min(512, Int(frequencies[i] * 1024 / rate)) }
            for i in noise.indices { noise[i] = 0 }
            filled = 0
            seeded = false
            duration = 0
            level = 0
            gainDB = 12
        }
        var detected = false
        for i in 0..<count {
            let value = samples[i * stride]
            frame[filled] = value.isFinite ? value : 0
            filled += 1
            if filled == 1024 {
                spectrum(fft)
                for j in 0..<512 { frame[j] = frame[j + 512] }
                filled = 512
                if trackPower() { detected = true }
            }
        }
        return detected
    }

    private func spectrum(_ fft: FFTSetup) {
        for i in 0..<512 {
            real[i] = frame[2*i] * window[2*i]
            imag[i] = frame[2*i+1] * window[2*i+1]
        }
        real.withUnsafeMutableBufferPointer { r in
            imag.withUnsafeMutableBufferPointer { im in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: im.baseAddress!)
                vDSP_fft_zrip(fft, &split, 1, 10, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &power, 1, 512)
            }
        }
    }

    private func trackPower() -> Bool {
        var total: Float = 0
        var active = 0
        var low = false
        for i in bands.indices {
            var sum: Float = 0
            for k in edges[i]..<edges[i+1] { sum += power[k] }
            bands[i] = sum * scale
            if bands[i] > max(1e-8, 2 * noise[i]) {
                active += 1
                if i < 3 { low = true }
            }
            total += max(0, bands[i] - 1.35 * noise[i])
        }
        let voiced = active >= 2 && low && total >= 1e-6 && hasSpeechPeaks(total)
        let hop = 512 / rate
        duration = voiced ? min(0.12, duration + hop) : duration * exp(-4 * hop)
        let onset = voiced && duration >= 0.035
        let rms = onset ? sqrt(Double(total)) : 0
        level += (rms - level) * (1 - exp(-hop / (rms > level ? 0.055 : 0.220)))
        // The reference stores gain alongside the envelope in a level snapshot.
        // Adapt only after sustained voicing, using the unsmoothed band RMS.
        if rms > 0, duration >= 0.12 {
            let target = min(24, max(0, 20 * log10(0.05 / rms)))
            gainDB += (target - gainDB) * (1 - exp(-hop / 3))
        }
        for i in bands.indices {
            let tau = bands[i] < noise[i] ? 0.120 : (voiced ? 5.0 : 0.350)
            noise[i] += (bands[i] - noise[i]) * (seeded || voiced ? Float(1 - exp(-hop / tau)) : 1)
        }
        if !voiced { seeded = true }
        return onset
    }

    private func hasSpeechPeaks(_ total: Float) -> Bool {
        var first: Int?
        for i in bands.indices where bands[i] - 1.35 * noise[i] > max(1e-8, total * 0.04) {
            var peak = edges[i]
            guard peak < edges[i+1] else { continue }
            for k in peak..<edges[i+1] where power[k] > power[peak] { peak = k }
            guard let start = first else { first = peak; continue }
            if peak - start <= 2 { continue }
            // Geometric / arithmetic mean over the middle three bands.
            var logs: Float = 0
            var sum: Float = 0
            let bins = edges[1]..<edges[4]
            for k in bins {
                let p = max(1e-12, power[k])
                sum += p
                logs += logf(p)
            }
            let n = Float(bins.count)
            return expf(logs / n) < 0.3 * sum / n
        }
        return false
    }
}
