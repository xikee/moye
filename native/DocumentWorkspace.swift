import AppKit

struct TabSession: Codable {
    let drafts: [Draft]
    let selected: Int

    static func read(from directory: URL) throws -> Self? {
        let store = directory.appendingPathComponent("tabs.json")
        let decoder = JSONDecoder()
        if FileManager.default.fileExists(atPath: store.path) {
            return try decoder.decode(Self.self, from: Data(contentsOf: store))
        }
        let legacy = directory.appendingPathComponent("draft.json")
        guard FileManager.default.fileExists(atPath: legacy.path) else { return nil }
        return try Self(drafts: [decoder.decode(Draft.self, from: Data(contentsOf: legacy))], selected: 0)
    }

    func write(to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: directory.appendingPathComponent("tabs.json"), options: .atomic)
    }
}

final class DocumentWindow: NSWindow {
    override func newWindowForTab(_ sender: Any?) { (delegate as? DocumentTab)?.newDocument() }
}

final class DocumentWorkspace: NSObject, NSApplicationDelegate {
    private(set) var tabs: [DocumentTab] = []
    var activeTab: DocumentTab? {
        (NSApp.keyWindow?.delegate as? DocumentTab) ?? lastSelected ?? tabs.last
    }
    private weak var lastSelected: DocumentTab?
    var pendingURLs: [URL] = []
    private(set) var folderURL: URL?
    private var sidebarFiles: [[String: String]] = []
    private var folderScan: BlockOperation?
    private let scanQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private(set) var sidebarPanel = "outline"
    private(set) var sidebarHidden = false

    func setSidebar(panel: String, hidden: Bool) {
        guard panel == "files" || panel == "outline", panel != sidebarPanel || hidden != sidebarHidden else { return }
        sidebarPanel = panel
        sidebarHidden = hidden
        for tab in tabs { tab.call("sidebar", [panel, hidden]) }
    }

    func showFolder(_ url: URL) {
        if folderURL != url {
            folderURL = url
            publishFiles([])
        }
        refreshFiles()
        setSidebar(panel: "files", hidden: false)
    }

    func sendFiles(to tab: DocumentTab) {
        tab.allowedFilePaths = Set(sidebarFiles.compactMap { $0["path"] })
        tab.call("files", [sidebarFiles, folderURL?.lastPathComponent ?? "最近打开"])
    }

    func refreshFiles() {
        folderScan?.cancel()
        guard let folder = folderURL else {
            let recent = isSmokeTest ? [] : UserDefaults.standard.stringArray(forKey: "recentFiles") ?? []
            publishFiles(recent.filter { FileManager.default.fileExists(atPath: $0) }.map { ["name": URL(fileURLWithPath: $0).lastPathComponent, "path": $0] })
            return
        }
        let scan = BlockOperation()
        scan.addExecutionBlock { [weak self, weak scan] in
            guard let scan = scan else { return }
            var entries: [[String: String]] = []
            let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
            if let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
                for case let url as URL in enumerator {
                    if scan.isCancelled { return }
                    let values = try? url.resourceValues(forKeys: Set(keys))
                    if values?.isSymbolicLink == true { enumerator.skipDescendants(); continue }
                    if values?.isRegularFile == true && ["md", "markdown", "mdown"].contains(url.pathExtension.lowercased()) {
                        let relative = url.pathComponents.dropFirst(folder.pathComponents.count).joined(separator: "/")
                        entries.append(["name": url.lastPathComponent, "path": url.path, "relative": relative])
                    }
                }
            }
            let sorted = entries.sorted { ($0["relative"] ?? "").localizedStandardCompare($1["relative"] ?? "") == .orderedAscending }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.folderScan === scan, !scan.isCancelled else { return }
                self.folderScan = nil
                self.publishFiles(sorted)
            }
        }
        folderScan = scan
        scanQueue.addOperation(scan)
    }

    private func publishFiles(_ files: [[String: String]]) {
        sidebarFiles = files
        for tab in tabs { sendFiles(to: tab) }
    }
    private var restoring = true
    private var terminating = false
    let isSmokeTest = ProcessInfo.processInfo.arguments.contains("--smoke-test")
    let supportURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MoYe", isDirectory: true)

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSWindow.allowsAutomaticWindowTabbing = false
        refreshFiles()
        let session: TabSession?
        do { session = isSmokeTest ? nil : try TabSession.read(from: supportURL) }
        catch {
            let alert = NSAlert(error: error)
            alert.messageText = "无法恢复标签草稿"
            alert.informativeText = "原草稿已保留在 \(supportURL.path)。\n\(error.localizedDescription)"
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        if let session = session, !session.drafts.isEmpty {
            for draft in session.drafts {
                let disk = draft.path.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
                _ = createTab(draft.resolvingDiskContent(disk), beside: tabs.last)
            }
            if tabs.indices.contains(session.selected) { select(tabs[session.selected]) }
        } else {
            _ = createTab(nil, beside: nil, runsSmokeSuite: isSmokeTest)
        }
        activeTab?.makeMenus()
        if !isSmokeTest {
            pendingURLs += ProcessInfo.processInfo.arguments.dropFirst().filter { !$0.hasPrefix("-") && FileManager.default.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
        }
        restoring = false
        NSApp.activate(ignoringOtherApps: true)
        drainPendingURLs()
    }

    func snapshot() -> TabSession {
        let loaded = tabs.compactMap { tab in tab.snapshot.map { (tab, $0) } }
        return TabSession(drafts: loaded.map { $0.1 }, selected: loaded.firstIndex { $0.0 === activeTab } ?? 0)
    }

    func persist() throws {
        guard !isSmokeTest, !restoring else { return }
        try snapshot().write(to: supportURL)
    }

    @discardableResult func createTab(_ draft: Draft?, beside parent: DocumentTab?, runsSmokeSuite: Bool = false) -> DocumentTab {
        let tab = DocumentTab(workspace: self, draft: draft, runsSmokeSuite: runsSmokeSuite)
        tabs.append(tab)
        tab.createWindow(beside: parent)
        return tab
    }

    func select(_ tab: DocumentTab) {
        tab.window.tabGroup?.selectedWindow = tab.window
        tab.window.makeKeyAndOrderFront(nil)
        didSelect(tab)
    }

    func didSelect(_ tab: DocumentTab) {
        lastSelected = tab
        tab.requestDiskCheck()
        // 菜单始终作用于当前标签，WebKit 的撤销和剪贴板仍走系统响应链。
        for menu in NSApp.mainMenu?.items ?? [] {
            for item in menu.submenu?.items ?? [] where item.target is DocumentTab { item.target = tab }
        }
    }

    func closed(_ tab: DocumentTab) {
        guard !terminating else { return }
        tabs.removeAll { $0 === tab }
        if lastSelected === tab { lastSelected = tabs.last }
        if let current = lastSelected { didSelect(current) }
        do { try persist() } catch { tab.showError("无法更新标签草稿", error.localizedDescription) }
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        pendingURLs += filenames.map { URL(fileURLWithPath: $0) }
        if tabs.isEmpty && !restoring { createTab(nil, beside: nil).makeMenus() }
        drainPendingURLs()
        sender.reply(toOpenOrPrint: .success)
    }

    func drainPendingURLs() {
        guard !restoring, !pendingURLs.isEmpty, let tab = activeTab, tab.canUseDocument else { return }
        let urls = pendingURLs
        pendingURLs.removeAll()
        for url in urls { tab.open(url) }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        activeTab?.requestDiskCheck()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let tab = activeTab { select(tab) }
        else { createTab(nil, beside: nil).makeMenus() }
        return true
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        var discarded: [DocumentTab] = []
        for tab in tabs where tab.dirty {
            select(tab)
            switch tab.unsavedDecision() {
            case .cancel: return .terminateCancel
            case .discard: discarded.append(tab)
            case .unchanged, .saved: break
            }
        }
        // 全部确认后再放弃，以便用户在后续某个标签取消退出时仍能继续编辑。
        for tab in discarded { tab.discardChanges() }
        return .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        terminating = true
        for tab in tabs { tab.recoveryWork?.cancel() }
        try? persist()
    }
}
