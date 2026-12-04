import Foundation
@testable import MPAppKit

/// `PreviewRenderer.renderAll` takes minutes on a CI runner, and several tests check files from the same full
/// render. They share one render per test process; each caller gets copies in its own directory.
@MainActor
enum SharedPreviews {
    private static var task: Task<PreviewRenderer.Output, Never>?

    static func renderAll(to directory: URL) async -> PreviewRenderer.Output {
        if task == nil {
            let shared = FileManager.default.temporaryDirectory
                .appendingPathComponent("MPPreviews-shared-\(UUID().uuidString)", isDirectory: true)
            task = Task { @MainActor in await PreviewRenderer.renderAll(to: shared) }
        }
        let out = await task!.value
        let fm = FileManager.default
        var problems = out.problems
        var files: [URL] = []
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            for f in out.files {
                let dst = directory.appendingPathComponent(f.lastPathComponent)
                try? fm.removeItem(at: dst)
                try fm.copyItem(at: f, to: dst)
                files.append(dst)
            }
        } catch {
            problems.append("copying shared previews: \(error.localizedDescription)")
        }
        return PreviewRenderer.Output(files: files, problems: problems)
    }
}
