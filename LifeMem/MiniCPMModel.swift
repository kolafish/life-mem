import CryptoKit
import Foundation

// Keep all file operations and native inference serial, even across sheet dismissal/reopening.
actor MiniCPMModel {
    static let shared = MiniCPMModel()
    private static let size = 6_819_610_624
    private static let digest = "eaf2ebe86871055a18785b2dc2ab57879db6da36bf6d01bf0a5742aef5870e17"
    private let directory: URL
    private let staged: URL
    private var model: URL { directory.appending(path: "MiniCPM5-Q3_gud-LCO.gguf") }
    private var partial: URL { directory.appending(path: "import.partial") }
    private let files = FileManager.default

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "MiniCPM", directoryHint: .isDirectory),
         staged: URL = URL.cachesDirectory.appending(path: "LifeMem-MiniCPM5.download")) {
        self.directory = directory
        self.staged = staged
    }

    enum Failure: LocalizedError {
        case incorrectFile, noSpace, notInstalled, inference(String)

        var errorDescription: String? {
            switch self {
            case .incorrectFile: "文件不完整或版本不匹配，请选择 MiniCPM5-15B-A2.5B 的 Q3_gud-LCO 版本。"
            case .noSpace: "请至少腾出 7.5 GB 空间后再导入。"
            case .notInstalled: "找不到已校验的模型，请重新导入。"
            case .inference(let message): message
            }
        }
    }

    private func hasExpectedSize(_ url: URL) -> Bool {
        // File URLs can cache the size of an earlier, interrupted transfer.
        guard let attributes = try? files.attributesOfItem(atPath: url.path) else { return false }
        return attributes[.type] as? FileAttributeType == .typeRegular
            && (attributes[.size] as? NSNumber)?.intValue == Self.size
    }

    func prepare(from selection: URL?, progress: @Sendable (Double) -> Void) throws -> Bool {
        // This actor owns partial. A previous process may have been killed before its defer ran.
        try removeIfPresent(partial)
        try Task.checkCancellation()
        if hasExpectedSize(model) { return true }
        // A paired Mac can stage this exact file directly in the app's caches.
        let source = selection ?? staged
        if selection == nil && !files.fileExists(atPath: staged.path) { return false }
        let scoped = selection?.startAccessingSecurityScopedResource() ?? false
        defer { if scoped { selection?.stopAccessingSecurityScopedResource() } }
        guard hasExpectedSize(source) else { throw Failure.incorrectFile }

        var folder = directory
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [
            .protectionKey: FileProtectionType.complete
        ])
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output: FileHandle?
        if selection != nil {
            guard files.createFile(atPath: partial.path, contents: nil, attributes: [
                .protectionKey: FileProtectionType.complete
            ]) else { throw Failure.noSpace }
            output = try FileHandle(forWritingTo: partial)
        } else {
            output = nil
        }
        defer {
            try? output?.close()
            if selection != nil { try? files.removeItem(at: partial) }
        }

        var hash = SHA256()
        var count = 0
        while let chunk = try autoreleasepool(invoking: { try input.read(upToCount: 4 * 1024 * 1024) }),
              !chunk.isEmpty {
            try Task.checkCancellation()
            count += chunk.count
            guard count <= Self.size else { throw Failure.incorrectFile }
            hash.update(data: chunk)
            do {
                try output?.write(contentsOf: chunk)
            } catch CocoaError.fileWriteOutOfSpace {
                throw Failure.noSpace
            } catch POSIXError.ENOSPC {
                throw Failure.noSpace
            }
            if count.isMultiple(of: 64 * 1024 * 1024) {
                progress(Double(count) / Double(Self.size))
            }
        }
        try output?.close()
        guard count == Self.size, hash.finalize().map({ String(format: "%02x", $0) }).joined() == Self.digest
        else { throw Failure.incorrectFile }
        try Task.checkCancellation()
        let verified = selection == nil ? staged : partial
        try files.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: verified.path)
        try removeIfPresent(model)
        try files.moveItem(at: verified, to: model)
        if selection != nil { try? files.removeItem(at: staged) }
        return true
    }

    func hasLocalFiles() -> Bool {
        [model, staged, partial].contains { files.fileExists(atPath: $0.path) }
    }

    private func removeIfPresent(_ url: URL) throws {
        if files.fileExists(atPath: url.path) { try files.removeItem(at: url) }
    }

    func remove() throws {
        try Task.checkCancellation()
        try removeIfPresent(partial)
        try removeIfPresent(staged)
        try removeIfPresent(model)
    }

    func answer(_ prompt: String, update: @Sendable (String) -> Void) throws -> String {
        try Task.checkCancellation()
        guard hasExpectedSize(model) else { throw Failure.notInstalled }
        var latest = ""
        let error = LMGenerateText(model.path, prompt, {
            Task.isCancelled || ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        }, { text in
            latest = text
            update(text)
        })
        try Task.checkCancellation()
        if ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            throw Failure.inference("手机温度较高，已停止生成。请稍后再试。")
        }
        if let error { throw Failure.inference(error) }
        return latest
    }
}
