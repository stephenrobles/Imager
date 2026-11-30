import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers
import UserNotifications

/// The list of files in the window and the machinery that runs them.
@Observable
final class OptimizationQueue {
    static let shared = OptimizationQueue()

    private(set) var jobs: [OptimizationJob] = []
    var selection: Set<OptimizationJob.ID> = []
    /// Folders still being walked for images.
    private(set) var pendingFolderScans = 0

    @ObservationIgnored let scheduler = CPUScheduler(limit: ProcessInfo.processInfo.activeProcessorCount)
    @ObservationIgnored let cache = ResultsCache()
    @ObservationIgnored private var jobsByPath: [String: OptimizationJob] = [:]
    /// Files Imager wrote itself (converted files, optimized copies), and names reserved for ones
    /// about to be written. A folder scan must not pick these up as new images.
    @ObservationIgnored private var producedPaths: Set<String> = []
    @ObservationIgnored private var wasBusy = false

    private init() {}

    var isBusy: Bool { pendingFolderScans > 0 || jobs.contains { $0.isBusy } }

    var selectedJobs: [OptimizationJob] { jobs.filter { selection.contains($0.id) } }

    /// The selection, or everything when nothing is selected (how the toolbar buttons work).
    var targetJobs: [OptimizationJob] { selection.isEmpty ? jobs : selectedJobs }

    // MARK: - Adding files

    /// Files are added as they are; folders are searched for images in the background.
    func add(_ urls: [URL]) {
        var files: [URL] = []
        for raw in urls {
            let url = raw.resolvingSymlinksInPath()
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                scanFolder(url)
            } else {
                files.append(url)
            }
        }
        addFiles(files)
    }

    /// - Parameter fromScan: the files came from walking a dropped folder, which can run into
    ///   files Imager is writing into that same folder; those are skipped.
    private func addFiles(_ urls: [URL], fromScan: Bool = false) {
        var added: [OptimizationJob] = []
        for url in urls {
            if fromScan, producedPaths.contains(url.path) { continue }
            if let existing = jobsByPath[url.path] {
                // Dropping a file again re-runs it.
                if !existing.isBusy { existing.start(queue: self) }
                continue
            }
            let job = OptimizationJob(url: url)
            jobsByPath[url.path] = job
            added.append(job)
        }
        guard !added.isEmpty else { return }
        jobs.append(contentsOf: added)
        for job in added { job.start(queue: self) }
    }

    private func scanFolder(_ folder: URL) {
        pendingFolderScans += 1
        let converting = AppSettings.shared.convertFormat != .keep
        Task {
            for await batch in Self.imageBatches(in: folder, converting: converting) {
                addFiles(batch, fromScan: true)
            }
            pendingFolderScans -= 1
            checkFinished()
        }
    }

    /// Walks a folder on a background thread, handing back images in growing batches so the
    /// first rows appear right away and a huge tree doesn't flood the main thread.
    nonisolated private static func imageBatches(in folder: URL, converting: Bool) -> AsyncStream<[URL]> {
        AsyncStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                var batch: [URL] = []
                var batchSize = 16
                let keys: [URLResourceKey] = [.isRegularFileKey]
                if let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
                    while let url = enumerator.nextObject() as? URL {
                        if Task.isCancelled { break }
                        guard ImageKind.isSupported(url, converting: converting), (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
                        batch.append(url)
                        if batch.count >= batchSize {
                            continuation.yield(batch)
                            batch.removeAll()
                            batchSize = min(256, batchSize * 4)
                        }
                    }
                }
                if !batch.isEmpty { continuation.yield(batch) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Files Imager writes

    /// Picks a free name next to `original` for a file Imager is about to write: the original's
    /// name plus `suffix`, with the given extension, numbered if that is taken. Runs on the main
    /// actor so two jobs working in one folder can never be handed the same name.
    /// - Parameter allowOriginalPath: the result may be the original's own path (an in-place
    ///   replacement). Never set when the original is being kept.
    func reserveDestination(nextTo original: URL, suffix: String = "", fileExtension: String, allowOriginalPath: Bool) -> URL {
        let folder = original.deletingLastPathComponent()
        let base = original.deletingPathExtension().lastPathComponent + suffix
        func isFree(_ url: URL) -> Bool {
            if url.path == original.path { return allowOriginalPath }
            return !producedPaths.contains(url.path) && !FileManager.default.fileExists(atPath: url.path)
        }
        var destination = folder.appending(path: "\(base).\(fileExtension)")
        var counter = 2
        while !isFree(destination) {
            destination = folder.appending(path: "\(base) \(counter).\(fileExtension)")
            counter += 1
        }
        if destination.path != original.path { producedPaths.insert(destination.path) }
        return destination
    }

    /// A reserved name that ended up unused (the write failed).
    func releaseDestination(_ url: URL) {
        producedPaths.remove(url.path)
    }

    /// The job now points at a file Imager wrote; dropping that file again re-runs the same row.
    func jobDidMove(_ job: OptimizationJob, to url: URL) {
        jobsByPath[url.path] = job
    }

    func openPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.resolvesAliases = true
        panel.allowedContentTypes = (AppSettings.shared.convertFormat == .keep ? ImageKind.optimizableTypes : ImageKind.convertibleTypes) + [.folder]
        panel.message = "Choose images or folders of images to shrink."
        panel.prompt = "Optimize"
        guard panel.runModal() == .OK else { return }
        add(panel.urls)
    }

    // MARK: - Actions

    /// Runs the selection (or everything) again. A second pass raises the effort level by one.
    func optimizeAgain(onlyOptimized: Bool = false) {
        var started = false
        var targets = selectedJobs
        if targets.count == 1, let only = targets.first, only.isBusy || !only.isOptimized, onlyOptimized {
            selection = []
            targets = jobs
        } else if targets.isEmpty {
            targets = jobs
        }
        for job in targets where !job.isBusy && (!onlyOptimized || job.isOptimized) {
            job.start(queue: self)
            started = true
        }
        if !started { NSSound.beep() }
    }

    var canOptimizeAgain: Bool {
        targetJobs.contains { !$0.isBusy }
    }

    var canOptimizeOptimizedAgain: Bool {
        targetJobs.contains { !$0.isBusy && $0.isOptimized }
    }

    func stop(_ ids: Set<OptimizationJob.ID>) {
        for job in jobs where ids.contains(job.id) { job.stop() }
    }

    func stopAll() {
        for job in jobs { job.stop() }
    }

    var canStop: Bool {
        (selection.isEmpty ? jobs : selectedJobs).contains { $0.isBusy }
    }

    func revert(_ ids: Set<OptimizationJob.ID>) {
        var failed = false
        for job in jobs where ids.contains(job.id) {
            let written = job.originalURL == nil ? nil : job.url
            if job.revert() {
                // A converted file is gone after a revert; its name is free again.
                if let written {
                    producedPaths.remove(written.path)
                    jobsByPath[written.path] = nil
                }
            } else {
                failed = true
            }
        }
        if failed { NSSound.beep() }
    }

    var canRevert: Bool {
        selectedJobs.contains(where: \.canRevert)
    }

    func remove(_ ids: Set<OptimizationJob.ID>) {
        for job in jobs where ids.contains(job.id) {
            job.cleanUp()
            // A converted or copied row is known under two paths: the file dropped and the file written.
            let paths: [String?] = [job.url.path, job.sourcePath, job.originalURL?.path]
            for path in paths.compactMap({ $0 }) {
                jobsByPath[path] = nil
                producedPaths.remove(path)
            }
        }
        jobs.removeAll { ids.contains($0.id) }
        selection.subtract(ids)
    }

    func clearFinished() {
        remove(Set(jobs.filter { !$0.isBusy }.map(\.id)))
    }

    var canClearFinished: Bool {
        jobs.contains { !$0.isBusy }
    }

    func showInFinder(_ ids: Set<OptimizationJob.ID>) {
        let urls = jobs.filter { ids.contains($0.id) }.map(\.url)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    func cleanUp() {
        for job in jobs { job.cleanUp() }
    }

    // MARK: - Finishing

    func jobDidFinish(_ job: OptimizationJob) {
        checkFinished()
    }

    private func checkFinished() {
        let busy = isBusy
        defer { wasBusy = busy }
        guard wasBusy, !busy else { return }
        let settings = AppSettings.shared
        if settings.bounceDockWhenDone, !NSApp.isActive {
            NSApp.requestUserAttention(.informationalRequest)
        }
        if settings.notifyWhenDone, !NSApp.isActive {
            Notifier.post(summary: summary)
        }
    }

    func noteBusy() {
        wasBusy = isBusy
    }

    // MARK: - Totals

    struct Summary {
        var files = 0
        var busy = 0
        var optimizedFiles = 0
        var originalBytes = 0
        var optimizedBytes = 0
        var bestSaving = 0.0
        var averageSaving = 0.0

        var savedBytes: Int { originalBytes - optimizedBytes }
        var overallSaving: Double { originalBytes > 0 ? 1 - Double(optimizedBytes) / Double(originalBytes) : 0 }
    }

    var summary: Summary {
        var summary = Summary()
        var savings = 0.0
        for job in jobs {
            summary.files += 1
            if job.isBusy { summary.busy += 1 }
            guard let original = job.originalSize, original > 0, let current = job.currentSize, current != original || job.status.isFinished else { continue }
            let saving = 1 - Double(current) / Double(original)
            summary.bestSaving = max(summary.bestSaving, saving)
            savings += saving
            summary.originalBytes += original
            summary.optimizedBytes += current
            summary.optimizedFiles += 1
        }
        if summary.optimizedFiles > 0 { summary.averageSaving = savings / Double(summary.optimizedFiles) }
        return summary
    }
}

/// A notification when a batch finishes while the app is in the background.
enum Notifier {
    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(summary: OptimizationQueue.Summary) {
        let content = UNMutableNotificationContent()
        content.title = "Images optimized"
        if summary.optimizedFiles > 0, summary.savedBytes > 0 {
            content.body = "Saved \(Format.size(summary.savedBytes)) across \(summary.optimizedFiles) files (\(Format.percent(summary.overallSaving)))."
        } else {
            content.body = "Finished \(summary.files) files."
        }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
