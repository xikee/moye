import Foundation

// 文档完成恢复前不能写入草稿；每次载入使用独立代次，隔离旧编辑器消息。
struct DocumentSession {
    private(set) var generation = 0
    private(set) var initialized = false
    private(set) var synchronized = false

    mutating func beginLoad() -> Int {
        generation += 1
        initialized = true
        synchronized = false
        return generation
    }

    mutating func finishLoad(_ generation: Int) {
        guard generation == self.generation else { return }
        synchronized = true
    }

    mutating func editorTerminated() { synchronized = false }

    func acceptsChange(_ generation: Int) -> Bool {
        initialized && generation == self.generation
    }
}

enum DiskBaseline: Equatable {
    case unchanged
    case modified
    case missing
    case unreadable(String)

    static func inspect(_ url: URL, savedContent: String) -> DiskBaseline {
        do {
            return try String(contentsOf: url, encoding: .utf8) == savedContent ? .unchanged : .modified
        } catch {
            let failure = error as NSError
            if failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoSuchFileError {
                return .missing
            }
            return .unreadable(error.localizedDescription)
        }
    }
}

enum LocalDocumentLink {
    case markdown(URL), pdf(URL)

    enum Failure: LocalizedError {
        case unsaved, invalid, outside, unsupported, missing
        var errorDescription: String? {
            switch self {
            case .unsaved: return "请先保存当前文档，再打开相对路径链接。"
            case .invalid: return "请使用本地相对文件路径，不要包含查询参数或标题锚点。"
            case .outside: return "只能打开当前文档所在目录及其子目录中的文件。"
            case .unsupported: return "本地链接仅支持 Markdown 和 PDF 文件。"
            case .missing: return "链接的文件不存在、不可读或不是普通文件。"
            }
        }
    }

    static func resolve(_ href: String, from document: URL?) throws -> Self {
        guard let document = document else { throw Failure.unsaved }
        guard !href.contains("?"), !href.contains("#"), let path = href.removingPercentEncoding,
              !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"),
              path.range(of: "^[a-zA-Z][a-zA-Z0-9+.-]*:", options: .regularExpression) == nil,
              path.rangeOfCharacter(from: .controlCharacters) == nil else { throw Failure.invalid }
        let base = document.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        // 逐段解析，避免先折叠 .. 再解析符号链接导致判断与实际打开的位置不同。
        var url = base
        for part in path.split(separator: "/") where part != "." {
            url = part == ".." ? url.deletingLastPathComponent() : url.appendingPathComponent(String(part)).resolvingSymlinksInPath()
            guard url.standardizedFileURL.pathComponents.starts(with: base.pathComponents) else { throw Failure.outside }
        }
        let kind: Self
        switch url.pathExtension.lowercased() {
        case "md", "markdown", "mdown": kind = .markdown(url)
        case "pdf": kind = .pdf(url)
        default: throw Failure.unsupported
        }
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isReadableFile(atPath: url.path) else { throw Failure.missing }
        return kind
    }
}

enum DocumentCapacity {
    // 提醒阈值而非读写上限，确保应用保存的文档仍然可以重新打开。
    static let warningBytes = 20 * 1024 * 1024

    static func needsWarning(byteCount: Int) -> Bool { byteCount >= warningBytes }

    static func needsSaveWarning(content: String, savedContent: String, newDestination: Bool) -> Bool {
        needsWarning(byteCount: content.utf8.count) &&
            (newDestination || !needsWarning(byteCount: savedContent.utf8.count))
    }
}
