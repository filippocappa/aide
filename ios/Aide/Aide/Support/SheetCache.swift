import Foundation

/// Each course's Sheets (summaries and formula sheets, `StudyCourse.sheets`) kept on the device, so they open with no
/// server: they come down whenever the app comes forward (at most every 30 minutes) and the Study page loads, a PDF
/// per file in Application Support/Aide/sheets, and go when they leave every course's Sheets.
@MainActor
final class SheetCache {
    static let shared = SheetCache()

    private let folder: URL
    private var downloaded: Date?

    init(folder: URL? = nil) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Aide", directoryHint: .isDirectory)
        self.folder = folder ?? base.appending(path: "sheets", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: true)
    }

    private func url(_ id: String) -> URL { folder.appending(path: "\(id).pdf") }

    /// The sheet's PDF as kept, or nil.
    func data(_ id: String) -> Data? { try? Data(contentsOf: url(id)) }

    func save(_ data: Data, for id: String) { try? data.write(to: url(id), options: .atomic) }

    /// Brings down the sheets not on the device yet and lets go of those no course lists any more.
    func download(_ api: APIClient, courses: [StudyCourse]? = nil, force: Bool = false) async {
        if !force, courses == nil, let downloaded, Date.now.timeIntervalSince(downloaded) < 1800 { return }
        let list: [StudyCourse]
        if let courses {
            list = courses
        } else if let overview = try? await api.study() {
            list = overview.courses
        } else {
            return
        }
        guard list.contains(where: { $0.sheets != nil }) else { return } // an older server: nothing to go by
        downloaded = .now
        let wanted = Set(list.flatMap { $0.sheets ?? [] }.map(\.id))
        for id in wanted where data(id) == nil {
            if let pdf = try? await api.fileData(id) { save(pdf, for: id) }
        }
        let kept = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in kept where file.pathExtension == "pdf" && !wanted.contains(file.deletingPathExtension().lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }
}
