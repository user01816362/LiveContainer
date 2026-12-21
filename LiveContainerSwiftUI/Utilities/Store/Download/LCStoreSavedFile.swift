import Foundation

struct LCStoreSavedFile: Identifiable, Sendable {
    let url: URL
    let source: String
    let size: Int64
    let date: Date
    var id: URL { url }
    var name: String {
        let stem = url.deletingPathExtension().lastPathComponent
        let parts = stem.split(separator: "-", maxSplits: 1)
        if source == "lc.store.appStore", parts.count == 2, Int(parts[0]) != nil {
            return String(parts[1])
        }
        return stem
    }

    static func list(in documents: URL) throws -> [Self] {
        let root = documents.resolvingSymlinksInPath()
        let manager = FileManager.default
        var files = [Self]()
        func entries(_ directory: URL) throws -> [URL] {
            guard manager.fileExists(atPath: directory.path),
                  directory.resolvingSymlinksInPath().path == directory.path else { return [] }
            // FileManager can return /private/var URLs for a /var directory.
            let names = try manager.contentsOfDirectory(atPath: directory.path)
            return names.filter { !$0.hasPrefix(".") }.map { directory.appendingPathComponent($0) }
        }
        func collect(_ directory: URL, source: String) throws {
            for url in try entries(directory) where url.pathExtension.lowercased() == "ipa" {
                guard let values = try? url.resourceValues(forKeys: [
                    .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey
                ]), values.isRegularFile == true, values.isSymbolicLink != true,
                   let bytes = values.fileSize, bytes > 0 else { continue }
                files.append(Self(url: url, source: source, size: Int64(bytes),
                                  date: values.contentModificationDate ?? .distantPast))
            }
        }
        try collect(root.appendingPathComponent("StoreDownloads"), source: "lc.store.appStore")
        try collect(root.appendingPathComponent("Decrypted"), source: "lc.store.files.local")
        for job in try entries(root.appendingPathComponent("Store/TestFlight"))
        where UUID(uuidString: job.lastPathComponent) != nil && job.hasDirectoryPath {
            try collect(job, source: "lc.store.testFlight")
        }
        return files.sorted { $0.date > $1.date }
    }

    func delete() throws {
        var url = self.url
        url.removeAllCachedResourceValues()
        guard url.resolvingSymlinksInPath().path == url.path,
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
              values.isRegularFile == true, values.fileSize == Int(size), values.contentModificationDate == date
        else { throw CocoaError(.fileReadUnknown) }
        try FileManager.default.removeItem(at: url)
    }
}
