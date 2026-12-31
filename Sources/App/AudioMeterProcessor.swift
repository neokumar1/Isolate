import AVFoundation
import Accelerate

/// One processor per tap. Its mutable DSP state is confined to that tap's audio callback.
final class AudioMeterProcessor: @unchecked Sendable {
    struct Reading: Sendable {
        let spectrum: [Float]
        let waveform: [Float]
        let peak: Float
    }

    private let fft = FFTAnalyzer()
    private var magnitudes = [Float](repeating: 0, count: 512)
    private var channelMagnitudes = [Float](repeating: 0, count: 512)
    private var smoothed: [Float]
    private var waveform: [Float]
    private var publishedSpectrum: [Float]
    private var publishedWaveform: [Float]
    private var lastUpdate: TimeInterval = 0
    private let bandCount: Int
    /// Only the master tap publishes the 30-bin waveform; stem meters read spectrum and peak.
    private let publishesWaveform: Bool

    init(bandCount: Int) {
        self.bandCount = bandCount
        publishesWaveform = bandCount == 32
        smoothed = Array(repeating: 0, count: bandCount)
        publishedSpectrum = Array(repeating: 0, count: bandCount)
        waveform = publishesWaveform ? Array(repeating: 0.05, count: 30) : []
        publishedWaveform = waveform
    }

    func process(_ buffer: AVAudioPCMBuffer) -> Reading? {
        let now = CACurrentMediaTime()
        guard now - lastUpdate >= 1.0 / 30.0,
              buffer.frameLength > 0, let channels = buffer.floatChannelData else { return nil }
        lastUpdate = now
        let frameCount = Int(buffer.frameLength)
        for bin in magnitudes.indices { magnitudes[bin] = 0 }
        // Taps deliver about 100 ms per buffer whatever size is requested. Analyse every
        // FFT-sized hop, newest first, so recent audio and short transients register.
        // Preserve right-only and opposite-phase stereo content in the display.
        for channel in 0..<Int(buffer.format.channelCount) {
            var start = max(0, frameCount - fft.fftSize)
            while true {
                fft.computeFFT(buffer: channels[channel] + start, frameCount: frameCount - start, outMagnitudes: &channelMagnitudes)
                for bin in magnitudes.indices { magnitudes[bin] = max(magnitudes[bin], channelMagnitudes[bin]) }
                if start == 0 { break }
                start = max(0, start - fft.fftSize)
            }
        }
        let nyquist = Float(buffer.format.sampleRate / 2)
        let maxFrequency = min(nyquist, 19_000)
        for band in 0..<bandCount {
            let low = 28 * pow(maxFrequency / 28, Float(band) / Float(bandCount))
            let high = 28 * pow(maxFrequency / 28, Float(band + 1) / Float(bandCount))
            let first = max(0, min(511, Int(low / nyquist * 512)))
            let last = max(first, min(511, Int(high / nyquist * 512)))
            var peak: Float = 0
            for bin in first...last { peak = max(peak, magnitudes[bin]) }
            let target = min(1, max(0, peak - 0.0015) * 18)
            let smoothing: Float = target > smoothed[band] ? 0.88 : 0.28
            smoothed[band] += (target - smoothed[band]) * smoothing
        }
        if publishesWaveform {
            for index in waveform.indices { waveform[index] = 0.05 }
            let blockSize = Int(buffer.frameLength) / waveform.count
            if blockSize > 0 {
                for index in waveform.indices {
                    for channel in 0..<Int(buffer.format.channelCount) {
                        var rms: Float = 0
                        vDSP_rmsqv(channels[channel] + index * blockSize, 1, &rms, vDSP_Length(blockSize))
                        if rms.isFinite { waveform[index] = min(1, max(waveform[index], rms * 5)) }
                    }
                }
            }
        }
        var peak: Float = 0
        for channel in 0..<Int(buffer.format.channelCount) {
            var channelPeak: Float = 0
            vDSP_maxmgv(channels[channel], 1, &channelPeak, vDSP_Length(buffer.frameLength))
            peak = max(peak, channelPeak)
        }
        copy(smoothed, into: &publishedSpectrum)
        if publishesWaveform { copy(waveform, into: &publishedWaveform) }
        return Reading(spectrum: publishedSpectrum, waveform: publishedWaveform, peak: peak)
    }

    private func copy(_ source: [Float], into destination: inout [Float]) {
        let count = min(source.count, destination.count)
        destination.withUnsafeMutableBufferPointer { dest in
            source.withUnsafeBufferPointer { src in
                guard count > 0, let destBase = dest.baseAddress, let srcBase = src.baseAddress else { return }
                destBase.update(from: srcBase, count: count)
            }
        }
    }
}
