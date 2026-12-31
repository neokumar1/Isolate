import AVFoundation
import CryptoKit

/// Only complete, validated generations are published into the persistent cache.
enum StemCache {
    static let root: URL = {
        if AppPreferences.isTesting {
            return FileManager.default.temporaryDirectory.appending(path: "IsolateTestCache-\(UUID().uuidString)")
        }
        return URL.applicationSupportDirectory.appending(path: "Isolate/Stems", directoryHint: .isDirectory)
    }()

    static func key(for source: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        var hash = SHA256()
        // Increment when the separation algorithm or model contract changes.
        hash.update(data: Data("Isolate-streaming-v5".utf8))
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func validFiles(in directory: URL) -> [URL]? {
        let stems = DemucsEngine.stemNames.map { directory.appending(path: "\($0).wav") }
        let urls = stems + [directory.appending(path: "original.wav")]
        var length: AVAudioFramePosition?
        for url in urls {
            guard let file = try? AVAudioFile(forReading: url), file.length > 0,
                  file.processingFormat.channelCount == 2,
                  file.processingFormat.sampleRate == DemucsEngine.sampleRate else { return nil }
            if let length, file.length != length { return nil }
            length = file.length
        }
        return stems
    }

    static func owns(_ directory: URL) -> Bool {
        let parent = directory.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        return parent == root.resolvingSymlinksInPath().standardizedFileURL
    }

    /// Removes staging and backup folders left behind when the app quit or crashed
    /// mid-separation. Call only while no separation is running: at launch, or from
    /// DemucsEngine once it holds the single separation slot. A backup exists only
    /// while an invalid cache is being replaced, so it never holds usable stems.
    /// Staging that another running copy of Isolate still locks is kept.
    static func removeAbandonedStaging() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for entry in entries where entry.lastPathComponent.hasPrefix(".partial-") || entry.lastPathComponent.hasPrefix(".backup-") {
            if entry.lastPathComponent.hasPrefix(".partial-"), isStagingLocked(entry) { continue }
            try? fm.removeItem(at: entry)
        }
    }

    private static let lockName = ".lock"

    /// Locks `staging` for as long as the returned descriptor stays open. The lock is
    /// released when the process exits or crashes. Returns -1 if it could not be taken;
    /// the separation still runs, unprotected as before.
    static func lockStaging(_ staging: URL) -> Int32 {
        let fd = open(staging.appending(path: lockName).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return -1 }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return -1
        }
        return fd
    }

    /// True while a live process holds the staging lock. Staging with no lock file,
    /// from a crash before it was made or from an older version, is abandoned.
    static func isStagingLocked(_ staging: URL) -> Bool {
        let fd = open(staging.appending(path: lockName).path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return errno != ENOENT && errno != ENOTDIR }
        defer { close(fd) }
        return flock(fd, LOCK_EX | LOCK_NB) != 0
    }

    /// Float32 stereo WAVs for the decoded original and four stems, plus headroom.
    static func requiredBytes(forFrames frames: Int) -> Int64 {
        Int64(frames) * Int64(MemoryLayout<Float>.size * 2) * 5 + (64 << 20)
    }

    /// Fails before decoding and inference when the cache volume cannot hold the result.
    /// Replacing an invalid cache keeps that generation until publication finishes, so
    /// its size (or another full generation when the size is unknown) is included.
    static func ensureSpace(forFrames frames: Int?, replacing destination: URL? = nil) throws {
        guard let frames else { return }
        var needed = requiredBytes(forFrames: frames)
        if let destination, FileManager.default.fileExists(atPath: destination.path) {
            needed += directoryBytes(at: destination) ?? requiredBytes(forFrames: frames)
        }
        var volume = root
        volume.removeAllCachedResourceValues()
        let available = try? volume.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        try ensureSpace(needed: needed, available: available)
    }

    static func directoryBytes(at directory: URL) -> Int64? {
        guard let enumerator = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
        ) else { return nil }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true else { continue }
            guard let size = values?.fileSize else { return nil }
            total += Int64(size)
        }
        return total
    }

    static func ensureSpace(needed: Int64, available: Int64?) throws {
        guard let available, available < needed else { return }
        throw DemucsError.insufficientDiskSpace(needed: needed, available: available)
    }

    static func publish(_ staging: URL, to destination: URL) throws {
        let fm = FileManager.default
        guard validFiles(in: staging) != nil else {
            throw DemucsError.conversionFailed("The separated audio is incomplete.")
        }
        if fm.fileExists(atPath: destination.path) {
            let backup = destination.deletingLastPathComponent().appending(path: ".backup-\(UUID().uuidString)")
            try fm.moveItem(at: destination, to: backup)
            do {
                try fm.moveItem(at: staging, to: destination)
            } catch {
                try? fm.moveItem(at: backup, to: destination)
                throw error
            }
            try? fm.removeItem(at: backup)
        } else {
            try fm.moveItem(at: staging, to: destination)
        }
        // Removed only after the move, so the staging folder is never left unlocked.
        try? fm.removeItem(at: destination.appending(path: lockName))
    }
}
