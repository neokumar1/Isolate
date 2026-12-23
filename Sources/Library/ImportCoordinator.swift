import SwiftUI
import SwiftData
import UniformTypeIdentifiers

@MainActor
@Observable
final class ImportCoordinator {
    private(set) var isImporting = false
    /// The file being separated and its 1-based position in the batch; nil between batches.
    private(set) var currentFileName: String?
    private(set) var batchIndex = 0
    private(set) var batchCount = 0
    /// Batch-level cancel. Survives the next file clearing `engine.lastImportCancelled`.
    private(set) var isCancelling = false
    private var task: Task<Void, Never>?
    private var openPanel: NSOpenPanel?
    nonisolated static let extensions: Set<String> = ["mp3", "wav", "flac", "m4a", "aac", "aiff", "aif", "aifc", "caf"]

    func chooseFiles(context: ModelContext, engine: AudioEngineManager) {
        guard !isImporting, !engine.isSplitting, openPanel == nil else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.extensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        openPanel = panel
        // Avoid a nested run loop inside SwiftUI's onChange transaction.
        panel.begin { [weak self] response in
            Task { @MainActor in
                self?.openPanel = nil
                if response == .OK { self?.importFiles(panel.urls, context: context, engine: engine) }
            }
        }
    }

    func cancel() {
        guard isImporting else { return }
        isCancelling = true
        task?.cancel()
    }

    func importFiles(_ urls: [URL], context: ModelContext, engine: AudioEngineManager) {
        guard !isImporting, !engine.isSplitting else { return }
        isImporting = true
        isCancelling = false
        task = Task {
            defer {
                isImporting = false
                isCancelling = false
                task = nil
                currentFileName = nil
                batchIndex = 0
                batchCount = 0
            }
            let audio = await Task.detached { Self.audioFiles(in: urls) }.value
            if Self.batchStopped(isCancelling) {
                return
            }
            guard !audio.isEmpty else {
                engine.showError("Choose MP3, WAV, FLAC, M4A, AAC, AIFF or CAF audio files, or a folder that contains them.")
                return
            }
            // A library track re-separated while the folder was listed holds the engine.
            await Self.waitWhileEngineBusy(engine, isCancelled: { self.isCancelling })
            if Self.batchStopped(isCancelling) {
                engine.showError(Self.cancelledSummary(remaining: audio.count))
                return
            }
            batchCount = audio.count
            var count = 0
            var lastTitle = ""
            var failures: [(name: String, reason: String)] = []
            var notImported = 0
            var saveError: Error?
            var saveFailedAt = 0
            for (index, url) in audio.enumerated() {
                if Self.batchStopped(isCancelling) {
                    notImported = audio.count - index
                    break
                }
                batchIndex = index + 1
                currentFileName = Self.title(for: url)
                Self.prefetch(Self.upcoming(after: index, in: audio))
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                engine.dismissError()
                do {
                    let imported: Bool
                    if let track = try Self.existingTrack(for: url, in: context) {
                        let previousStems = track.vocalStemURL.deletingLastPathComponent()
                        if let data = await splitWhenReady(url: url, engine: engine) {
                            track.vocalStemURL = data.vocalStemURL
                            track.drumStemURL = data.drumStemURL
                            track.bassStemURL = data.bassStemURL
                            track.otherStemURL = data.otherStemURL
                            do { try context.save() }
                            catch { context.rollback(); throw error }
                            engine.updateTrackTitle(id: track.id, newTitle: track.title)
                            if !engine.isExporting { await Self.deleteReplacedCache(previousStems, context: context) }
                            imported = true
                        } else { imported = false }
                    } else if let data = await splitWhenReady(url: url, engine: engine) {
                        // Keep the engine's stored id (`url.path`) so existing libraries still match.
                        let track = TrackModel(id: data.id, title: Self.title(for: url), originalURL: data.originalURL,
                            vocalStemURL: data.vocalStemURL, bassStemURL: data.bassStemURL,
                            drumStemURL: data.drumStemURL, otherStemURL: data.otherStemURL)
                        context.insert(track)
                        do { try context.save() }
                        catch { context.rollback(); throw error }
                        engine.updateTrackTitle(id: track.id, newTitle: track.title)
                        count += 1
                        lastTitle = track.title
                        imported = true
                    } else { imported = false }
                    if Self.batchStopped(isCancelling) || engine.lastImportCancelled {
                        notImported = audio.count - index - 1
                        break
                    }
                    if !imported {
                        failures.append((url.lastPathComponent, Self.reason(from: engine.errorMessage)))
                    }
                } catch {
                    saveError = error
                    saveFailedAt = index
                    break
                }
            }
            if count > 0, !NSApp.isActive {
                MenuBarManager.shared.sendBatchCompletionNotification(count: count, lastTitle: lastTitle)
            }
            if let saveError {
                engine.showError(Self.saveFailureMessage(saveError, remaining: audio.count - saveFailedAt - 1))
            } else if let summary = Self.summary(failures: failures, total: audio.count, notImported: notImported) {
                engine.showError(summary)
            }
        }
    }

    func acceptDrop(_ providers: [NSItemProvider], context: ModelContext, engine: AudioEngineManager) -> Bool {
        guard !isImporting, !engine.isSplitting, openPanel == nil else { return false }
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        // Reserve the import slot before loading asynchronous item providers.
        isImporting = true
        Task {
            var urls: [URL] = []
            for provider in fileProviders {
                let url: URL? = await withCheckedContinuation { continuation in
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                        if let data = item as? Data {
                            continuation.resume(returning: URL(dataRepresentation: data, relativeTo: nil))
                        } else { continuation.resume(returning: item as? URL) }
                    }
                }
                if let url { urls.append(url) }
            }
            isImporting = false
            importFiles(urls, context: context, engine: engine)
        }
        return true
    }

    /// Supported audio files in the given order; folders contribute their audio
    /// files recursively in Finder name order. A file listed twice is imported once.
    nonisolated static func audioFiles(in urls: [URL]) -> [URL] {
        var seen = Set<String>()
        var files: [URL] = []
        func add(_ url: URL) {
            if extensions.contains(url.pathExtension.lowercased()), seen.insert(url.standardizedFileURL.path).inserted {
                files.append(url)
            }
        }
        for url in urls where url.isFileURL {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            guard values?.isDirectory == true, values?.isPackage != true else {
                add(url)
                continue
            }
            guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil,
                                                                  options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
                continue
            }
            var found: [URL] = []
            for case let file as URL in enumerator {
                found.append(file)
            }
            found.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            found.forEach(add)
        }
        return files
    }

    /// How many queued files iCloud Drive fetches ahead of the one separating.
    nonisolated static let prefetchCount = 1

    nonisolated static func upcoming(after index: Int, in files: [URL]) -> ArraySlice<URL> {
        files.dropFirst(index + 1).prefix(prefetchCount)
    }

    nonisolated static func prefetch(_ files: ArraySlice<URL>) {
        guard !files.isEmpty else { return }
        let files = Array(files)
        Task.detached(priority: .utility) {
            for url in files where StreamingAudio.isCloudPlaceholder(url) {
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            }
        }
    }

    nonisolated static func title(for url: URL) -> String {
        AudioEngineManager.displayTitle(for: url)
    }

    /// Deletes a stem folder that a reimport replaced, unless a track still uses it.
    /// Engine recovery still calls this synchronously; the filesystem delete runs
    /// off the main actor and finishes before return so callers can observe it.
    static func removeReplacedCache(_ directory: URL, context: ModelContext) {
        guard shouldRemoveReplacedCache(directory, context: context) else { return }
        deleteCacheDirectory(directory)
    }

    private static func deleteReplacedCache(_ directory: URL, context: ModelContext) async {
        guard shouldRemoveReplacedCache(directory, context: context) else { return }
        await Task.detached(priority: .utility) {
            deleteCacheDirectory(directory)
        }.value
    }

    nonisolated private static func deleteCacheDirectory(_ directory: URL) {
        if Thread.isMainThread {
            DispatchQueue.global(qos: .utility).sync {
                try? FileManager.default.removeItem(at: directory)
            }
        } else {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private static func shouldRemoveReplacedCache(_ directory: URL, context: ModelContext) -> Bool {
        let path = directory.standardizedFileURL.path
        guard StemCache.owns(directory), FileManager.default.fileExists(atPath: path),
              let tracks = try? context.fetch(FetchDescriptor<TrackModel>()),
              !tracks.contains(where: { $0.vocalStemURL.deletingLastPathComponent().standardizedFileURL.path == path })
        else { return false }
        return true
    }

    /// Existing rows keep whatever id they were stored with. Match canonical
    /// paths so `/tmp/a` and `/private/tmp/a` do not become two library entries.
    static func existingTrack(for url: URL, in context: ModelContext) throws -> TrackModel? {
        let path = url.path
        let canonical = url.standardizedFileURL.path
        if path == canonical {
            let descriptor = FetchDescriptor<TrackModel>(predicate: #Predicate { $0.id == path })
            if let track = try context.fetch(descriptor).first { return track }
        } else {
            let descriptor = FetchDescriptor<TrackModel>(predicate: #Predicate { $0.id == path || $0.id == canonical })
            if let track = try context.fetch(descriptor).first { return track }
        }
        return try context.fetch(FetchDescriptor<TrackModel>()).first {
            $0.id == path || $0.id == canonical
                || $0.originalURL.path == path
                || $0.originalURL.standardizedFileURL.path == canonical
        }
    }

    private func splitWhenReady(url: URL, engine: AudioEngineManager) async -> TrackData? {
        while true {
            if Self.batchStopped(isCancelling) { return nil }
            await Self.waitWhileEngineBusy(engine, isCancelled: { self.isCancelling })
            if Self.batchStopped(isCancelling) { return nil }
            if let data = await engine.loadAndSplitAudio(url: url) { return data }
            if Self.batchStopped(isCancelling) || engine.lastImportCancelled { return nil }
            // `loadAndSplitAudio` returns nil immediately when another split holds the engine.
            if engine.isSplitting { continue }
            return nil
        }
    }

    private static func waitWhileEngineBusy(_ engine: AudioEngineManager, isCancelled: () -> Bool) async {
        while engine.isSplitting, !isCancelled(), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    private static func batchStopped(_ isCancelling: Bool) -> Bool {
        isCancelling || Task.isCancelled
    }

    private static func cancelledSummary(remaining: Int) -> String {
        remaining == 1
            ? "Import cancelled; 1 remaining file was not imported."
            : "Import cancelled; \(remaining) remaining files were not imported."
    }

    static func saveFailureMessage(_ error: Error, remaining: Int) -> String {
        var message = "Could not save the library: \(error.localizedDescription)"
        if remaining > 0 {
            message += remaining == 1
                ? " 1 remaining file was not imported."
                : " \(remaining) remaining files were not imported."
        }
        return message
    }

    private static func reason(from message: String?) -> String {
        guard let message, !message.isEmpty else { return "The import did not finish." }
        let prefix = "Import failed: "
        return message.hasPrefix(prefix) ? String(message.dropFirst(prefix.count)) : message
    }

    /// One message naming every failed file, so earlier failures are not lost.
    static func summary(failures: [(name: String, reason: String)], total: Int, notImported: Int) -> String? {
        var parts: [String] = []
        if total == 1, let failure = failures.first {
            parts.append("Could not import '\(failure.name)': \(failure.reason)")
        } else if !failures.isEmpty {
            let listed = failures.prefix(3).map { "'\($0.name)': \($0.reason)" }
            let more = failures.count > 3 ? " (+\(failures.count - 3) more)" : ""
            parts.append("\(failures.count) of \(total) files could not be imported. " + listed.joined(separator: " ") + more)
        }
        if notImported > 0 {
            parts.append("Import cancelled; \(notImported) remaining \(notImported == 1 ? "file was" : "files were") not imported.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}
