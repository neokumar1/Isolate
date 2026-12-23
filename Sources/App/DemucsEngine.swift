import Foundation
import CoreML
@preconcurrency import AVFoundation
import Accelerate
import os

public enum DemucsError: LocalizedError, Sendable {
    case modelNotFound(String)
    case modelLoadFailed(String)
    /// The model loads, but this macOS computes it incorrectly on every available path.
    case modelIncompatibleWithSystem(String)
    case conversionFailed(String)
    /// A source file that cannot be read; the message is already user-facing.
    case unreadableSource(String)
    case insufficientDiskSpace(needed: Int64, available: Int64)
    case invalidAudioFormat

    public var errorDescription: String? {
        switch self {
        case .modelNotFound(let msg): return "CoreML Model Not Found: \(msg)"
        case .modelLoadFailed(let msg): return "Model Could Not Be Loaded: \(msg)"
        case .modelIncompatibleWithSystem(let detail):
            return "This version of macOS computes the separation model incorrectly on this Mac (\(detail)), so Isolate will not separate with it. Update to macOS 26 or later to separate songs."
        case .conversionFailed(let msg): return "Audio Conversion Failed: \(msg)"
        case .unreadableSource(let msg): return msg
        case .insufficientDiskSpace(let needed, let available):
            let size = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            return "Not enough disk space: separating this track needs about \(size(needed)) free, and \(size(available)) is available."
        case .invalidAudioFormat: return "Invalid Audio Format"
        }
    }
}

public struct SplitProgressInfo: Sendable {
    public let fraction: Double
    public let currentChunk: Int
    public let totalChunks: Int
    public let elapsedSeconds: Double
    public let estimatedRemainingSeconds: Double
    public let statusMessage: String
    public let secondsPerChunk: Double
    public let realtimeMultiplier: Double
    
    public init(
        fraction: Double,
        currentChunk: Int,
        totalChunks: Int,
        elapsedSeconds: Double,
        estimatedRemainingSeconds: Double,
        statusMessage: String,
        secondsPerChunk: Double = 0,
        realtimeMultiplier: Double = 0
    ) {
        self.fraction = fraction
        self.currentChunk = currentChunk
        self.totalChunks = totalChunks
        self.elapsedSeconds = elapsedSeconds
        self.estimatedRemainingSeconds = estimatedRemainingSeconds
        self.statusMessage = statusMessage
        self.secondsPerChunk = secondsPerChunk
        self.realtimeMultiplier = realtimeMultiplier
    }
}

public actor DemucsEngine {
    public static let shared = DemucsEngine()
    
    private var model: MLModel?
    /// One shared load, so a cancelled import never starts a second compile.
    private var modelLoad: Task<MLModel, Error>?
    private var modelRelease: Task<Void, Never>?
    private struct TimingHistory: Codable {
        var modelLoad: Double
        var decodePerSecond: Double
        var chunk: Double
        var finalization: Double
    }
    private static let timingKey = "Isolate.SeparationTiming.v1"
    private static var shouldPersistTiming: Bool {
        !AppPreferences.isTesting &&
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    }
    /// Core ML holds a large working set while the model stays loaded. Reloading
    /// from its compiled cache is quick next to a separation, so an idle model is
    /// released; a batch keeps it because each file starts before this elapses.
    private var idleModelLifetime: Duration = .seconds(60)
    
    /// HTDemucs uses 10 s chunks at 44.1 kHz with a 5 s hop; stems are vocals, drums, bass, other.
    public static let sampleRate: Double = 44100.0
    public static let chunkSize: Int = 441000
    public static let hopSize: Int = 220500
    public static let stemNames: [String] = ["vocals", "drums", "bass", "other"]
    
    private init() {}
    
    // MARK: - Model loading

    /// Returns the model, sharing one in-flight load. Cancelling an import ends its
    /// wait at once; the load finishes in the background for the next import.
    private func loadedModel() async throws -> MLModel {
        if let model { return model }
        let load: Task<MLModel, Error>
        if let modelLoad {
            load = modelLoad
        } else {
            load = Task.detached(priority: .userInitiated) { try await Self.loadModel() }
            modelLoad = load
            Task { await finishModelLoad(load) }
        }
        let loaded = try await Self.value(of: load)
        model = loaded
        return loaded
    }

    private func finishModelLoad(_ load: Task<MLModel, Error>) async {
        let result = await load.result
        guard modelLoad == load else { return }
        modelLoad = nil
        guard case .success(let loaded) = result else { return }
        model = loaded
        // A load abandoned by a cancelled import must not stay resident.
        if !isSeparating { scheduleModelRelease() }
    }

    private func scheduleModelRelease() {
        modelRelease?.cancel()
        let lifetime = idleModelLifetime
        modelRelease = Task {
            try? await Task.sleep(for: lifetime)
            guard !Task.isCancelled else { return }
            releaseIdleModel()
        }
    }

    /// Drops the loaded model unless a separation is using it.
    func releaseIdleModel() {
        guard !isSeparating else { return }
        model = nil
    }

    var isModelLoaded: Bool { model != nil }

    /// Tests shorten the lifetime to observe a release.
    func setIdleModelLifetime(_ lifetime: Duration) {
        idleModelLifetime = lifetime
    }

    /// Awaits a task's result while letting the caller's cancellation end the wait.
    private static func value<T: Sendable>(of task: Task<T, Error>) async throws -> T {
        let pending = OSAllocatedUnfairLock<CheckedContinuation<T, Error>?>(initialState: nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending.withLock { $0 = continuation }
                if Task.isCancelled {
                    pending.withLock { $0.take() }?.resume(throwing: CancellationError())
                    return
                }
                Task {
                    let result = await task.result
                    pending.withLock { $0.take() }?.resume(with: result)
                }
            }
        } onCancel: {
            pending.withLock { $0.take() }?.resume(throwing: CancellationError())
        }
    }

    private static func loadModel() async throws -> MLModel {
        let fileManager = FileManager.default
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Isolate")
        try fileManager.createDirectory(at: appSupport, withIntermediateDirectories: true)
        let appSupportCompiledURL = appSupport.appendingPathComponent("HTDemucs.mlmodelc")
        
        // 1. Check in Bundle.main (Resources)
        var candidateModelURLs: [URL] = []
        if let bundleCompiledURL = Bundle.main.url(forResource: "HTDemucs", withExtension: "mlmodelc") {
            candidateModelURLs.append(bundleCompiledURL)
        }
        if let resURL = Bundle.main.resourceURL?.appendingPathComponent("HTDemucs.mlmodelc"),
           fileManager.fileExists(atPath: resURL.path) {
            candidateModelURLs.append(resURL)
        }
        
        // 2. Check in Application Support
        if fileManager.fileExists(atPath: appSupportCompiledURL.path) {
            candidateModelURLs.append(appSupportCompiledURL)
        }
        
        // 3. Check for .mlpackage in AppSupport or Bundle to compile on-the-fly
        var candidatePackages: [URL] = []
        if let bundlePkg = Bundle.main.url(forResource: "HTDemucs_CoreML_FP16", withExtension: "mlpackage") {
            candidatePackages.append(bundlePkg)
        }
        if let resPkg = Bundle.main.resourceURL?.appendingPathComponent("HTDemucs_CoreML_FP16.mlpackage"),
           fileManager.fileExists(atPath: resPkg.path) {
            candidatePackages.append(resPkg)
        }
        let appSupportPkg = appSupport.appendingPathComponent("HTDemucs_CoreML_FP16.mlpackage")
        if fileManager.fileExists(atPath: appSupportPkg.path) {
            candidatePackages.append(appSupportPkg)
        }
        return try await loadModel(compiled: candidateModelURLs, packages: candidatePackages,
                                   compiledCache: appSupportCompiledURL)
    }

    static func loadModel(compiled: [URL], packages: [URL], compiledCache appSupportCompiledURL: URL) async throws -> MLModel {
        let fileManager = FileManager.default
        // Only the first failure is reported: it belongs to the preferred location.
        var failure: String?
        
        // Try loading candidate pre-compiled models
        for url in unique(compiled) {
            do {
                return try verifiedModel(at: url).model
            } catch let error as DemucsError {
                if case .modelIncompatibleWithSystem = error { throw error }
                failure = failure ?? loadFailure(url, error)
            } catch {
                failure = failure ?? loadFailure(url, error)
            }
        }
        
        for pkgURL in unique(packages) {
            do {
                // The shared load task prevents a second compile while this one awaits.
                // Validate before replacing the cached compiled model.
                let temporary = try await MLModel.compileModel(at: pkgURL)
                defer { try? fileManager.removeItem(at: temporary) }
                let config = MLModelConfiguration()
                config.computeUnits = try verifiedModel(at: temporary).computeUnits
                if fileManager.fileExists(atPath: appSupportCompiledURL.path) {
                    _ = try fileManager.replaceItemAt(appSupportCompiledURL, withItemAt: temporary)
                } else {
                    try fileManager.moveItem(at: temporary, to: appSupportCompiledURL)
                }
                return try MLModel(contentsOf: appSupportCompiledURL, configuration: config)
            } catch let error as DemucsError {
                if case .modelIncompatibleWithSystem = error { throw error }
                failure = failure ?? loadFailure(pkgURL, error)
            } catch {
                failure = failure ?? loadFailure(pkgURL, error)
            }
        }
        
        // A model that is present but unusable needs a different fix than a missing one.
        if let failure {
            throw DemucsError.modelLoadFailed("\(failure) Replace it with the validated model described in MODEL.md.")
        }
        throw DemucsError.modelNotFound("Install the complete Isolate release, or follow MODEL.md to place HTDemucs.mlmodelc in ~/Library/Application Support/Isolate.")
    }

    // MARK: - Model self-test

    /// Core ML's CPU implementation of an operation in this network is wrong on macOS 14
    /// and 15: measured on hosted Macs, the stems reconstruct a test signal at about 3 dB
    /// instead of 42 dB, while the GPU path on macOS 14 and every path on macOS 26 are
    /// correct. Which path runs on a real Mac depends on the OS and hardware, so every
    /// loaded model separates a built-in signal first and each compute path is tried until
    /// one reconstructs it. A model that fails everywhere is never used.
    static let selfTestFloorDB = 20.0

    /// Last compute path that passed the reconstruction self-test. After an idle
    /// release the next load tries this path first, still running the self-test.
    private static let lastPassingComputeUnits = OSAllocatedUnfairLock<MLComputeUnits?>(initialState: nil)

    static func verifiedModel(at url: URL) throws -> (model: MLModel, computeUnits: MLComputeUnits) {
        let preferred = lastPassingComputeUnits.withLock { $0 }
        let verified = try verifiedComputePath(load: { units in
            let config = MLModelConfiguration()
            config.computeUnits = units
            let model = try MLModel(contentsOf: url, configuration: config)
            try validateModel(model)
            return model
        }, reconstructionDB: selfTestReconstructionDB, preferred: preferred)
        lastPassingComputeUnits.withLock { $0 = verified.computeUnits }
        return verified
    }

    /// Keep compute-path selection independent of Core ML so failures on one device
    /// can be exercised deterministically without requiring that hardware.
    static func verifiedComputePath<Model>(load: (MLComputeUnits) throws -> Model,
                                          reconstructionDB: (Model) throws -> Double,
                                          preferred: MLComputeUnits? = nil) throws
        -> (model: Model, computeUnits: MLComputeUnits) {
        var measured: [String] = []
        var evaluatedOutput = false
        var paths: [(MLComputeUnits, String)] = [(.all, "all"), (.cpuAndGPU, "CPU and GPU"),
                                                 (.cpuAndNeuralEngine, "CPU and Neural Engine"), (.cpuOnly, "CPU")]
        if let preferred, let index = paths.firstIndex(where: { $0.0 == preferred }), index > 0 {
            paths.insert(paths.remove(at: index), at: 0)
        }
        for (units, name) in paths {
            do {
                let model = try load(units)
                let quality = try reconstructionDB(model)
                evaluatedOutput = true
                if quality.isFinite, quality >= selfTestFloorDB { return (model, units) }
                // Invalid tensor output returns -infinity. Converting that (or NaN)
                // to Int traps, so diagnostics must also handle nonfinite results.
                let result = quality.isFinite ? String(format: "%.0f dB", quality) : "invalid output"
                measured.append("\(name) \(result)")
            } catch {
                // A GPU/ANE loading or prediction failure must not prevent a
                // working CPU path from being tried on the same Mac.
                measured.append("\(name): \(error.localizedDescription)")
            }
        }
        guard evaluatedOutput else {
            throw DemucsError.modelLoadFailed(measured.joined(separator: "; "))
        }
        throw DemucsError.modelIncompatibleWithSystem("self-test: " + measured.joined(separator: ", "))
    }

    /// Separates ten seconds of a bass, melody and kick mix and returns how closely the four
    /// stems add back up to it, in dB. HTDemucs output sums to its input; a faulty compute
    /// path does not.
    static func selfTestReconstructionDB(_ model: MLModel) throws -> Double {
        let n = chunkSize
        let input = try MLMultiArray(shape: [1, 2, NSNumber(value: n)], dataType: .float32)
        let samples = input.dataPointer.assumingMemoryBound(to: Float.self)
        let melody: [Double] = [440, 494, 523, 587, 659, 587, 523, 494]
        var sum = 0.0, squares = 0.0
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let bass = 0.35 * sin(2 * Double.pi * 55 * t)
            let lead = 0.2 * sin(2 * Double.pi * melody[Int(t / 0.5) % melody.count] * t) * (0.6 + 0.4 * sin(2 * Double.pi * 5 * t))
            let beat = t.truncatingRemainder(dividingBy: 0.5)
            let kick = 0.5 * sin(2 * Double.pi * 60 * beat) * exp(-beat * 18)
            samples[i] = Float(bass + lead + kick)
            samples[n + i] = Float(bass + 0.8 * lead + kick)
            let mono = Double(samples[i] + samples[n + i]) / 2
            sum += mono
            squares += mono * mono
        }
        let mean = sum / Double(n)
        let deviation = max(1e-4, sqrt(max(0, squares / Double(n) - mean * mean)))
        for i in 0..<(2 * n) { samples[i] = Float((Double(samples[i]) - mean) / deviation) }
        let provider = try MLDictionaryFeatureProvider(dictionary: ["audio": MLFeatureValue(multiArray: input)])
        guard let output = try model.prediction(from: provider).featureValue(for: "sources")?.multiArrayValue,
              output.shape.map(\.intValue) == [1, 4, 2, n],
              output.dataType == .float16 || output.dataType == .float32 else { return -.infinity }
        let strides = output.strides.map(\.intValue)
        let isFloat32 = output.dataType == .float32
        var signal = 0.0, error = 0.0
        for channel in 0..<2 {
            // The edges carry reflection padding; judge the interior.
            for i in 44_100..<(n - 44_100) {
                var total = 0.0
                for stem in 0..<4 {
                    let index = stem * strides[1] + channel * strides[2] + i * strides[3]
                    total += isFloat32
                        ? Double(output.dataPointer.assumingMemoryBound(to: Float.self)[index])
                        : Double(Float(output.dataPointer.assumingMemoryBound(to: Float16.self)[index]))
                }
                guard total.isFinite else { return -.infinity }
                let x = Double(samples[channel * n + i])
                signal += x * x
                error += (total - x) * (total - x)
            }
        }
        return 10 * log10(signal / max(error, 1e-12))
    }

    /// Bundle lookups by name and by resource path can return the same model.
    private static func unique(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    private static func loadFailure(_ url: URL, _ error: Error) -> String {
        let reason = if case DemucsError.modelLoadFailed(let message) = error { message } else { error.localizedDescription }
        return "\((url.path as NSString).abbreviatingWithTildeInPath) could not be used. \(reason)"
    }
    
    // MARK: - Streaming separation

    private var isSeparating = false

    /// Launch-time cache cleanup that cannot race a separation this process starts.
    public func removeAbandonedStaging() {
        guard !isSeparating else { return }
        StemCache.removeAbandonedStaging()
    }

    /// Uses a rolling ten-second overlap accumulator and writes completed hops to disk.
    public func splitAudio(
        url: URL,
        progressCallback: @escaping @Sendable (SplitProgressInfo) -> Void
    ) async throws -> [URL] {
        guard !isSeparating else {
            throw DemucsError.conversionFailed("Another separation is still running.")
        }
        isSeparating = true
        modelRelease?.cancel()
        defer {
            isSeparating = false
            scheduleModelRelease()
        }
        // Holding the only separation slot means no other staging folder is live.
        StemCache.removeAbandonedStaging()
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let startTime = CACurrentMediaTime()
        func report(_ fraction: Double, _ message: String, chunk: Int = 0, total: Int = 0,
                    secondsPerChunk: Double = 0, remaining: Double = 0) {
            progressCallback(SplitProgressInfo(
                fraction: fraction, currentChunk: chunk, totalChunks: total,
                elapsedSeconds: CACurrentMediaTime() - startTime,
                estimatedRemainingSeconds: remaining,
                statusMessage: message, secondsPerChunk: secondsPerChunk,
                realtimeMultiplier: secondsPerChunk > 0 ? 5 / secondsPerChunk : 0
            ))
        }
        try Task.checkCancellation()
        try await StreamingAudio.downloadIfNeeded(url) { report(0, "DOWNLOADING FROM ICLOUD...") }
        report(0, "CHECKING AUDIO CACHE...")
        let key = try StemCache.key(for: url)
        let destination = StemCache.root.appending(path: key, directoryHint: .isDirectory)
        if let cached = StemCache.validFiles(in: destination) {
            report(1, "LOADED FROM CACHE")
            return cached
        }
        let fm = FileManager.default
        try fm.createDirectory(at: StemCache.root, withIntermediateDirectories: true)
        let declaredFrames = try StreamingAudio.declaredFrames(of: url)
        try StemCache.ensureSpace(forFrames: declaredFrames, replacing: destination)
        try StreamingAudio.probeFirstBlock(of: url)
        let history = Self.shouldPersistTiming
            ? UserDefaults.standard.data(forKey: Self.timingKey)
                .flatMap { try? JSONDecoder().decode(TimingHistory.self, from: $0) }
            : nil
        let expectedChunks = declaredFrames.map { ($0 + Self.hopSize - 1) / Self.hopSize + 1 }
        let expectedDuration = declaredFrames.map { Double($0) / Self.sampleRate }
        let knownWork = history.flatMap { past -> Double? in
            guard let expectedChunks, let expectedDuration else { return nil }
            return max(0, past.decodePerSecond * expectedDuration +
                       past.chunk * Double(expectedChunks) + past.finalization)
        } ?? 0
        let wasModelLoaded = model != nil
        let modelStart = CACurrentMediaTime()
        report(0.01, "LOADING SEPARATION MODEL...",
               remaining: knownWork > 0 ? knownWork + (model == nil ? max(0, history?.modelLoad ?? 0) : 0) : 0)
        let model = try await loadedModel()
        let modelLoadSeconds = CACurrentMediaTime() - modelStart
        try Task.checkCancellation()
        try Self.validateModel(model)
        let staging = StemCache.root.appending(path: ".partial-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        // A second running copy of Isolate (say, the DMG copy beside /Applications)
        // shares this cache and sweeps staging; the lock marks this folder as live.
        let stagingLock = StemCache.lockStaging(staging)
        defer { if stagingLock >= 0 { close(stagingLock) } }
        report(0.02, "DECODING AUDIO...", remaining: knownWork)
        let decodeStart = CACurrentMediaTime()
        let original = staging.appending(path: "original.wav")
        let stats = try StreamingAudio.decode(url, to: original)
        let decodeSeconds = CACurrentMediaTime() - decodeStart
        let inputFile = try AVAudioFile(forReading: original)
        let chunkSize = Self.chunkSize
        let hopSize = Self.hopSize
        let totalChunks = (stats.frames + hopSize - 1) / hopSize + 1
        let previousChunkSeconds = history?.chunk ?? 0
        report(0.03, "PREPARING STEMS...",
               remaining: previousChunkSeconds * Double(totalChunks) + (history?.finalization ?? 0))
        let inputArray = try MLMultiArray(shape: [1, 2, NSNumber(value: chunkSize)], dataType: .float32)
        let input = inputArray.dataPointer.assumingMemoryBound(to: Float.self)
        guard let windowBuffer = AVAudioPCMBuffer(pcmFormat: StreamingAudio.format, frameCapacity: AVAudioFrameCount(chunkSize)),
              let outputBuffer = AVAudioPCMBuffer(pcmFormat: StreamingAudio.format, frameCapacity: AVAudioFrameCount(hopSize)) else {
            throw DemucsError.invalidAudioFormat
        }
        var writers = try Self.stemNames.map {
            try AVAudioFile(forWriting: staging.appending(path: "\($0).wav"), settings: StreamingAudio.settings)
        }
        var window = [Float](repeating: 0, count: chunkSize)
        vDSP_hann_window(&window, vDSP_Length(chunkSize), Int32(vDSP_HANN_DENORM))
        var accumulators = (0..<8).map { _ in [Float](repeating: 0, count: chunkSize) }
        var weights = [Float](repeating: 0, count: chunkSize)
        var scaled = [Float](repeating: 0, count: chunkSize)
        var clamped = [Float](repeating: 0, count: hopSize)
        let inferenceStart = CACurrentMediaTime()
        var recentChunks: [Double] = []
        var lastChunkEnd = inferenceStart
        for chunk in 0..<totalChunks {
            try Task.checkCancellation()
            let sourceStart = chunk * hopSize - hopSize
            try StreamingAudio.readWindow(file: inputFile, start: sourceStart, count: chunkSize, into: windowBuffer)
            var negMean = -stats.mean
            var deviation = stats.standardDeviation
            for channel in 0..<2 {
                let samples = windowBuffer.floatChannelData![channel]
                let dest = input + channel * chunkSize
                vDSP_vsadd(samples, 1, &negMean, dest, 1, vDSP_Length(chunkSize))
                vDSP_vsdiv(dest, 1, &deviation, dest, 1, vDSP_Length(chunkSize))
            }
            let provider = try MLDictionaryFeatureProvider(dictionary: ["audio": MLFeatureValue(multiArray: inputArray)])
            let prediction = try await model.prediction(from: provider)
            try Task.checkCancellation()
            guard let output = prediction.featureValue(for: "sources")?.multiArrayValue else {
                throw DemucsError.conversionFailed("The model did not return separated audio.")
            }
            try Self.accumulate(output, into: &accumulators, weights: &weights, window: window,
                                mean: stats.mean, standardDeviation: stats.standardDeviation, scaled: &scaled)
            let first = max(0, -sourceStart)
            let end = min(hopSize, stats.frames - sourceStart)
            if end > first {
                let hopCount = end - first
                outputBuffer.frameLength = AVAudioFrameCount(hopCount)
                var floor: Float = 1e-5
                weights.withUnsafeBufferPointer { weight in
                    clamped.withUnsafeMutableBufferPointer { clamped in
                        vDSP_vthr(weight.baseAddress! + first, 1, &floor,
                                  clamped.baseAddress!, 1, vDSP_Length(hopCount))
                    }
                }
                for stem in 0..<4 {
                    for channel in 0..<2 {
                        let samples = outputBuffer.floatChannelData![channel]
                        accumulators[stem * 2 + channel].withUnsafeBufferPointer { acc in
                            clamped.withUnsafeBufferPointer { clamped in
                                vDSP_vdiv(clamped.baseAddress!, 1, acc.baseAddress! + first, 1,
                                          samples, 1, vDSP_Length(hopCount))
                            }
                        }
                        for i in 0..<hopCount {
                            guard samples[i].isFinite else {
                                throw DemucsError.conversionFailed("The model produced invalid audio samples.")
                            }
                        }
                    }
                    try writers[stem].write(from: outputBuffer)
                }
            }
            // Only the overlap is retained for the following chunk.
            for channel in 0..<8 {
                accumulators[channel].withUnsafeMutableBufferPointer { samples in
                    samples.baseAddress!.update(from: samples.baseAddress! + hopSize, count: hopSize)
                    (samples.baseAddress! + hopSize).update(repeating: 0, count: hopSize)
                }
            }
            weights.withUnsafeMutableBufferPointer { samples in
                samples.baseAddress!.update(from: samples.baseAddress! + hopSize, count: hopSize)
                (samples.baseAddress! + hopSize).update(repeating: 0, count: hopSize)
            }
            let now = CACurrentMediaTime()
            let duration = now - lastChunkEnd
            lastChunkEnd = now
            recentChunks.append(duration)
            if recentChunks.count > 7 { recentChunks.removeFirst() }
            let sorted = recentChunks.sorted()
            let measuredPace = sorted[sorted.count / 2]
            // The first prediction can pay a one-time compile/warm-up cost.
            // Prefer a previous completed import until several chunks agree.
            let etaPace = chunk < 2 && previousChunkSeconds > 0
                ? previousChunkSeconds : measuredPace
            let remaining = Double(totalChunks - chunk - 1) * etaPace +
                (history?.finalization ?? 0)
            report(0.03 + 0.95 * Double(chunk + 1) / Double(totalChunks), "SEPARATING STEMS...",
                   chunk: chunk + 1, total: totalChunks,
                   secondsPerChunk: measuredPace, remaining: remaining)
        }
        let inferenceSeconds = CACurrentMediaTime() - inferenceStart
        writers.removeAll() // Close files before validating their headers.
        try Task.checkCancellation()
        try StemCache.publish(staging, to: destination)
        let finalizationSeconds = CACurrentMediaTime() - inferenceStart - inferenceSeconds
        let measured = TimingHistory(
            modelLoad: wasModelLoaded ? (history?.modelLoad ?? 0) :
                ((history?.modelLoad).map { 0.4 * $0 + 0.6 * modelLoadSeconds } ?? modelLoadSeconds),
            decodePerSecond: decodeSeconds / max(1, Double(stats.frames) / Self.sampleRate),
            chunk: recentChunks.count > 2 ? recentChunks.sorted()[recentChunks.count / 2] :
                inferenceSeconds / Double(totalChunks),
            finalization: finalizationSeconds
        )
        if Self.shouldPersistTiming, let data = try? JSONEncoder().encode(measured) {
            UserDefaults.standard.set(data, forKey: Self.timingKey)
        }
        report(1, "SEPARATION COMPLETE")
        return Self.stemNames.map { destination.appending(path: "\($0).wav") }
    }

    private static func validateModel(_ model: MLModel) throws {
        guard let input = model.modelDescription.inputDescriptionsByName["audio"]?.multiArrayConstraint,
              input.shape.map(\.intValue) == [1, 2, chunkSize],
              let output = model.modelDescription.outputDescriptionsByName["sources"]?.multiArrayConstraint,
              output.shape.map(\.intValue) == [1, 4, 2, chunkSize] else {
            throw DemucsError.modelLoadFailed("The model must accept audio [1, 2, 441000] and return sources [1, 4, 2, 441000].")
        }
    }

    static func accumulate(_ output: MLMultiArray, into accumulators: inout [[Float]],
                           weights: inout [Float], window: [Float], mean: Float,
                           standardDeviation: Float) throws {
        var scaled = [Float](repeating: 0, count: chunkSize)
        try accumulate(output, into: &accumulators, weights: &weights, window: window,
                       mean: mean, standardDeviation: standardDeviation, scaled: &scaled)
    }

    private static func accumulate(_ output: MLMultiArray, into accumulators: inout [[Float]],
                                   weights: inout [Float], window: [Float], mean: Float,
                                   standardDeviation: Float, scaled: inout [Float]) throws {
        guard output.shape.map(\.intValue) == [1, 4, 2, chunkSize],
              output.dataType == .float16 || output.dataType == .float32 else {
            throw DemucsError.conversionFailed("The model returned an unsupported audio tensor.")
        }
        let strides = output.strides.map(\.intValue)
        let step = strides[3]
        let isFloat32 = output.dataType == .float32
        // Normalization subtracts the mix's mean once. Restore it once across
        // the four stems, not once per stem (which adds three extra DC offsets).
        let stemMean = mean / Float(stemNames.count)
        // Resolve the tensor type and storage once; per-sample Objective-C
        // property reads dominated this loop. Arithmetic order is unchanged.
        output.withUnsafeBytes { raw in
            window.withUnsafeBufferPointer { window in
                var deviation = standardDeviation
                var mean = stemMean
                for stem in 0..<4 {
                    for channel in 0..<2 {
                        let offset = stem * strides[1] + channel * strides[2]
                        accumulators[stem * 2 + channel].withUnsafeMutableBufferPointer { target in
                            if step == 1 {
                                scaled.withUnsafeMutableBufferPointer { scaled in
                                    if isFloat32 {
                                        let samples = raw.baseAddress!.assumingMemoryBound(to: Float.self)
                                        scaled.baseAddress!.update(from: samples + offset, count: chunkSize)
                                    } else {
                                        let samples = raw.baseAddress!.assumingMemoryBound(to: Float16.self)
                                        for i in 0..<chunkSize { scaled[i] = Float(samples[offset + i]) }
                                    }
                                    vDSP_vsmul(scaled.baseAddress!, 1, &deviation, scaled.baseAddress!, 1, vDSP_Length(chunkSize))
                                    vDSP_vsadd(scaled.baseAddress!, 1, &mean, scaled.baseAddress!, 1, vDSP_Length(chunkSize))
                                    // Separate multiply and add so accumulation matches the scalar rounding of
                                    // (sample * std + mean) * window, rather than a fused multiply-add.
                                    vDSP_vmul(scaled.baseAddress!, 1, window.baseAddress!, 1, scaled.baseAddress!, 1, vDSP_Length(chunkSize))
                                    vDSP_vadd(target.baseAddress!, 1, scaled.baseAddress!, 1, target.baseAddress!, 1, vDSP_Length(chunkSize))
                                }
                            } else if isFloat32 {
                                let samples = raw.baseAddress!.assumingMemoryBound(to: Float.self)
                                for i in 0..<chunkSize {
                                    target[i] += (samples[offset + i * step] * standardDeviation + stemMean) * window[i]
                                }
                            } else {
                                let samples = raw.baseAddress!.assumingMemoryBound(to: Float16.self)
                                for i in 0..<chunkSize {
                                    target[i] += (Float(samples[offset + i * step]) * standardDeviation + stemMean) * window[i]
                                }
                            }
                        }
                    }
                }
            }
        }
        weights.withUnsafeMutableBufferPointer { weights in
            window.withUnsafeBufferPointer { window in
                vDSP_vadd(weights.baseAddress!, 1, window.baseAddress!, 1,
                          weights.baseAddress!, 1, vDSP_Length(chunkSize))
            }
        }
    }

}
