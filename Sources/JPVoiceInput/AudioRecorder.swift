@preconcurrency import AVFoundation
import Foundation

final class AudioRecorder: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Float] = []
    private var isRecording = false
    private var levelEnergy: Double = 0
    private var levelSamples: Int = 0
    private var smoothedLevel: Float = 0
    private var activeConverter: AVAudioConverter?
    private var reusableOutBuffer: AVAudioPCMBuffer?

    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    var onLevelUpdate: (@Sendable (Float) -> Void)?

    var sampleCount: Int {
        lock.lock()
        let count = samples.count
        lock.unlock()
        return count
    }

    /// Copies a subrange of the recorded 16kHz mono PCM into a new array without sharing
    /// the underlying buffer (avoids Copy-on-Write stalls on the audio tap thread).
    func copySamples(from start: Int, to end: Int? = nil) -> [Float] {
        lock.lock()
        let clampedStart = max(0, min(start, samples.count))
        let clampedEnd = max(clampedStart, min(end ?? samples.count, samples.count))
        let slice = Array(samples[clampedStart..<clampedEnd])
        lock.unlock()
        return slice
    }

    func start() throws {
        lock.lock()
        if isRecording {
            lock.unlock()
            return
        }
        lock.unlock()

        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let converter = AVAudioConverter(from: inputFormat, to: targetFormat)
        else {
            throw NSError(domain: "AudioRecorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to initialize audio converter"])
        }

        lock.lock()
        samples = []
        samples.reserveCapacity(16_000 * 10)
        levelEnergy = 0
        levelSamples = 0
        smoothedLevel = 0
        activeConverter = converter
        reusableOutBuffer = nil
        isRecording = true
        lock.unlock()

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            self?.processBuffer(buffer, converter: converter)
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            // Roll back cleanly so subsequent recordings can succeed
            inputNode.removeTap(onBus: 0)
            engine.stop()
            lock.lock()
            isRecording = false
            activeConverter = nil
            reusableOutBuffer = nil
            lock.unlock()
            throw error
        }
    }

    func stop() -> [Float] {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()

        // Drain any remaining resampler tail from the converter
        lock.lock()
        let converter = activeConverter
        activeConverter = nil
        reusableOutBuffer = nil
        isRecording = false
        lock.unlock()

        if let converter {
            drainConverter(converter)
        }

        lock.lock()
        var captured: [Float] = []
        swap(&captured, &samples)
        lock.unlock()

        onLevelUpdate?(0)
        return captured
    }

    private func drainConverter(_ converter: AVAudioConverter) {
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 1024) else { return }
        while true {
            outBuf.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: outBuf, error: &error) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            if error != nil || status == .error { break }
            let count = Int(outBuf.frameLength)
            if count > 0, let channelData = outBuf.floatChannelData?[0] {
                lock.lock()
                samples.append(contentsOf: UnsafeBufferPointer(start: channelData, count: count))
                lock.unlock()
            }
            if status == .endOfStream || count == 0 { break }
        }
    }

    private func processBuffer(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        // 1. Compute energy locally outside lock
        let rawCount = Int(buffer.frameLength)
        var localEnergy: Double = 0
        if rawCount > 0, let rawData = buffer.floatChannelData?[0] {
            for i in 0..<rawCount {
                let s = Double(rawData[i])
                localEnergy += s * s
            }
        }

        // 2. Convert to 16kHz mono Float32 for transcription
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let outFrames = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio))
        var convertedCount = 0
        var convertedBuffer: AVAudioPCMBuffer?

        if outFrames > 0 {
            let outBuf: AVAudioPCMBuffer?
            if let existing = reusableOutBuffer, existing.frameCapacity >= outFrames {
                existing.frameLength = 0
                outBuf = existing
            } else {
                let created = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(outFrames, 2048))
                reusableOutBuffer = created
                outBuf = created
            }

            if let outBuf {
                var error: NSError?
                final class OneShotBox: @unchecked Sendable {
                    var consumed = false
                    let buffer: AVAudioPCMBuffer
                    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
                }
                let box = OneShotBox(buffer)
                let status = converter.convert(to: outBuf, error: &error) { _, outStatus in
                    if box.consumed {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    box.consumed = true
                    outStatus.pointee = .haveData
                    return box.buffer
                }
                if error == nil && status != .error {
                    convertedCount = Int(outBuf.frameLength)
                    convertedBuffer = outBuf
                }
            }
        }

        // 3. Single short critical section for both level & samples
        var emittedLevel: Float?
        lock.lock()
        if isRecording {
            if rawCount > 0 {
                let sr = buffer.format.sampleRate
                let stepSamples = max(1, Int(sr / 20.0))
                levelEnergy += localEnergy
                levelSamples += rawCount
                if levelSamples >= stepSamples {
                    let rms = sqrt(levelEnergy / Double(levelSamples))
                    let db = 20.0 * log10(max(rms, 1e-6))
                    let raw = min(1.0, max(0.0, (db + 55.0) / 40.0))
                    let dt = Double(levelSamples) / sr
                    let tau = raw > Double(smoothedLevel) ? 0.075 : 0.2
                    let coeff = exp(-dt / tau)
                    smoothedLevel = Float(raw + (Double(smoothedLevel) - raw) * coeff)
                    emittedLevel = smoothedLevel
                    levelEnergy = 0
                    levelSamples = 0
                }
            }
            if convertedCount > 0, let channelData = convertedBuffer?.floatChannelData?[0] {
                samples.append(contentsOf: UnsafeBufferPointer(start: channelData, count: convertedCount))
            }
        }
        lock.unlock()

        if let level = emittedLevel {
            onLevelUpdate?(level)
        }
    }
}
