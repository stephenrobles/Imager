import Foundation

/// Puts an optimized file in place of the original. The original goes to the Trash so it can be
/// brought back, and the replacement keeps the file's identity when asked to.
nonisolated enum FileSaver {
    struct Outcome: Sendable {
        /// Where the file now lives (normally unchanged).
        let url: URL
        /// Where the original went, for Revert. Nil when it could not be kept.
        let revertURL: URL?
    }

    enum Failure: Error, LocalizedError {
        case folderNotWritable
        case truncatedOutput
        case cannotReplace(String)

        var errorDescription: String? {
            switch self {
            case .folderNotWritable: "The folder isn't writable"
            case .truncatedOutput: "The optimized file looks truncated, so the original was kept"
            case .cannotReplace(let reason): "The optimized file could not be saved: \(reason)"
            }
        }
    }

    /// - Parameters:
    ///   - preservePermissions: rewrites the original file's contents in place so hard links,
    ///     ownership, permissions and extended attributes survive (slightly slower).
    ///   - preserveDates: copies the creation and modification dates onto the new file.
    static func replace(original url: URL, with optimized: TempFile, preservePermissions: Bool, preserveDates: Bool) throws -> Outcome {
        let fm = FileManager.default
        let folder = url.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: folder.path) else { throw Failure.folderNotWritable }

        // Dropbox has lost files that were moved and trashed in quick succession; take the simple path there.
        let isDropbox = fm.fileExists(atPath: folder.appending(path: ".dropbox").path) || url.path.contains("/Dropbox/")

        let data = try Data(contentsOf: optimized.url)
        guard data.count == optimized.size, data.count >= 30 else { throw Failure.truncatedOutput }

        var sourceToMove = optimized.url
        if preservePermissions && !isDropbox {
            // Move the original to a hidden name, copy it back under its own name (that copy is what
            // gets trashed), then overwrite the hidden file's bytes so its inode and metadata carry on.
            let hidden = folder.appending(path: ".\(url.deletingPathExtension().lastPathComponent)~imager.\(url.pathExtension)")
            if fm.fileExists(atPath: hidden.path) { try? fm.removeItem(at: hidden) }
            try fm.moveItem(at: url, to: hidden)
            do {
                try fm.copyItem(at: hidden, to: url)
                let handle = try FileHandle(forWritingTo: hidden)
                try handle.write(contentsOf: data)
                try handle.truncate(atOffset: UInt64(data.count))
                try handle.close()
            } catch {
                // Put the original back under its name before giving up.
                try? fm.removeItem(at: url)
                try? fm.moveItem(at: hidden, to: url)
                throw Failure.cannotReplace(error.localizedDescription)
            }
            sourceToMove = hidden
        }

        if preserveDates, let attributes = try? fm.attributesOfItem(atPath: url.path) {
            var dates: [FileAttributeKey: Any] = [:]
            if let created = attributes[.creationDate] { dates[.creationDate] = created }
            if let modified = attributes[.modificationDate] { dates[.modificationDate] = modified }
            try? fm.setAttributes(dates, ofItemAtPath: sourceToMove.path)
        }

        // Trash the original; fall back to a ~bak rename on volumes without a Trash.
        var revertURL: URL?
        if !isDropbox, let trashed = trash(url) {
            revertURL = trashed
        } else {
            let backup = folder.appending(path: "\(url.lastPathComponent)~bak.\(url.pathExtension)")
            try? fm.removeItem(at: backup)
            do {
                try fm.moveItem(at: url, to: backup)
            } catch {
                throw Failure.cannotReplace(error.localizedDescription)
            }
            if isDropbox { sleep(1) }
            revertURL = trash(backup) ?? backup
        }

        do {
            try fm.moveItem(at: sourceToMove, to: url)
        } catch {
            // Try to restore the original so the user never loses the file.
            if let revertURL { try? fm.moveItem(at: revertURL, to: url) }
            throw Failure.cannotReplace(error.localizedDescription)
        }
        if isDropbox { sleep(1) }
        removeStaleAttributes(url)
        return Outcome(url: url, revertURL: revertURL)
    }

    /// Moves the original back into place.
    static func revert(original url: URL, from revertURL: URL, expectedSize: Int) throws -> URL {
        let fm = FileManager.default
        guard TempFile.size(of: revertURL) == expectedSize else {
            throw Failure.cannotReplace("the saved original has changed")
        }
        var result: NSURL?
        try fm.replaceItem(at: url, withItemAt: revertURL, backupItemName: nil, options: .usingNewMetadataOnly, resultingItemURL: &result)
        return (result as URL?) ?? url
    }

    /// Puts a converted file at `destination` (a free name the queue reserved next to the
    /// original), then trashes the original unless asked to keep it. Returns where the new file is
    /// and where the original went, if it went anywhere.
    static func placeConverted(original url: URL, converted: TempFile, destination: URL, keepOriginal: Bool, preserveDates: Bool) throws -> Outcome {
        let fm = FileManager.default
        let folder = url.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: folder.path) else { throw Failure.folderNotWritable }
        copyDates(from: url, to: converted.url, when: preserveDates)
        if destination.path == url.path {
            // Same name and extension (a mislabeled .jpg converted to JPEG): an in-place replacement.
            // Only reachable when the original isn't being kept; see `OptimizationQueue.reserveDestination`.
            return try replace(original: url, with: converted, preservePermissions: false, preserveDates: preserveDates)
        }
        var revertURL: URL?
        if !keepOriginal {
            revertURL = trash(url)
            if revertURL == nil {
                let backup = folder.appending(path: "\(url.lastPathComponent)~bak.\(url.pathExtension)")
                try? fm.removeItem(at: backup)
                try fm.moveItem(at: url, to: backup)
                revertURL = trash(backup) ?? backup
            }
        }
        do {
            try fm.copyItem(at: converted.url, to: destination)
        } catch {
            if let revertURL { try? fm.moveItem(at: revertURL, to: url) }
            throw Failure.cannotReplace(error.localizedDescription)
        }
        removeStaleAttributes(destination)
        return Outcome(url: destination, revertURL: revertURL)
    }

    /// Saves an optimized result as a new file at `destination`, leaving the original untouched.
    /// Used when the original is being kept and the image wasn't converted.
    static func writeCopy(of original: URL, optimized: TempFile, destination: URL, preserveDates: Bool) throws -> Outcome {
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: destination.deletingLastPathComponent().path) else { throw Failure.folderNotWritable }
        guard TempFile.size(of: optimized.url) == optimized.size, optimized.size >= 30 else { throw Failure.truncatedOutput }
        copyDates(from: original, to: optimized.url, when: preserveDates)
        do {
            try fm.copyItem(at: optimized.url, to: destination)
        } catch {
            throw Failure.cannotReplace(error.localizedDescription)
        }
        removeStaleAttributes(destination)
        return Outcome(url: destination, revertURL: nil)
    }

    /// Replaces a file Imager itself wrote earlier (a converted file or an optimized copy) with a
    /// smaller version. Nothing goes to the Trash: the file being replaced is not anyone's original.
    static func overwriteOwnFile(_ url: URL, with optimized: TempFile) throws -> Outcome {
        let data: Data
        do { data = try Data(contentsOf: optimized.url) } catch { throw Failure.cannotReplace(error.localizedDescription) }
        guard data.count == optimized.size, data.count >= 30 else { throw Failure.truncatedOutput }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw Failure.cannotReplace(error.localizedDescription)
        }
        return Outcome(url: url, revertURL: nil)
    }

    private static func copyDates(from source: URL, to target: URL, when enabled: Bool) {
        guard enabled, let attributes = try? FileManager.default.attributesOfItem(atPath: source.path) else { return }
        var dates: [FileAttributeKey: Any] = [:]
        if let created = attributes[.creationDate] { dates[.creationDate] = created }
        if let modified = attributes[.modificationDate] { dates[.modificationDate] = modified }
        try? FileManager.default.setAttributes(dates, ofItemAtPath: target.path)
    }

    /// Undoes a conversion: removes the converted file and moves the original back to its path.
    static func revertConversion(converted: URL, original: URL, from revertURL: URL, expectedSize: Int) throws {
        let fm = FileManager.default
        guard TempFile.size(of: revertURL) == expectedSize else {
            throw Failure.cannotReplace("the saved original has changed")
        }
        // Never delete whatever now sits at the original's path; the user may have put it there.
        guard !fm.fileExists(atPath: original.path) else {
            throw Failure.cannotReplace("a file named \(original.lastPathComponent) is already there")
        }
        try fm.moveItem(at: revertURL, to: original)
        if converted.path != original.path { try? fm.removeItem(at: converted) }
    }

    private static func trash(_ url: URL) -> URL? {
        var trashed: NSURL?
        if (try? FileManager.default.trashItem(at: url, resultingItemURL: &trashed)) != nil {
            return trashed as URL?
        }
        return nil
    }

    /// Finder info, resource forks, quarantine flags and download origins describe the old bytes.
    private static func removeStaleAttributes(_ url: URL) {
        let stale = ["com.apple.FinderInfo", "com.apple.ResourceFork", "com.apple.quarantine", "com.apple.metadata:kMDItemWhereFroms"]
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return }
            for name in stale { removexattr(path, name, 0) }
        }
    }
}
