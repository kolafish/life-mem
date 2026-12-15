import Foundation

// This standalone Mac test exercises only file management, never the native backend.
func LMGenerateText(_ path: String, _ question: String, _ cancelled: () -> Bool, _ update: (String) -> Void) -> String? {
    preconditionFailure("准备模型时不应加载推理库")
}

@main
struct MiniCPMImportChecks {
    static func main() async throws {
        let files = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let directory = root.appending(path: "model", directoryHint: .isDirectory)
        let partial = directory.appending(path: "import.partial")
        let staged = root.appending(path: "staged")
        let external = root.appending(path: "external.gguf")
        let sample = Data("未完成的导入".utf8)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        try sample.write(to: partial)
        let worker = MiniCPMModel(directory: directory, staged: staged)
        let ready = try await worker.prepare(from: nil, progress: { _ in })
        precondition(!ready && !files.fileExists(atPath: partial.path))

        try sample.write(to: external)
        try sample.write(to: staged)
        for source in [nil, external] {
            try sample.write(to: partial)
            do {
                _ = try await worker.prepare(from: source, progress: { _ in })
                preconditionFailure("错误大小的文件应拒绝导入")
            } catch MiniCPMModel.Failure.incorrectFile {}
            let canRemove = await worker.hasLocalFiles()
            precondition(canRemove && !files.fileExists(atPath: partial.path))
        }

        try sample.write(to: partial)
        try await worker.remove()
        try await worker.remove()
        let remaining = await worker.hasLocalFiles()
        let retained = try Data(contentsOf: external)
        precondition(!remaining && retained == sample)
        print("MiniCPM 导入中断、无效文件与清理检查通过")
    }
}
