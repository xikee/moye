import AppKit
import WebKit
import UniformTypeIdentifiers
import PDFKit

// 编辑内容由原生层持有；WebView 只负责排版和编辑交互。
final class ResourceHandler: NSObject, WKURLSchemeHandler {
    var documentDirectory: URL?
    let root: URL

    init(root: URL) { self.root = root }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else { return }
        let isDocument = url.host == "document"
        guard url.host == "app" || isDocument,
              let base = isDocument ? documentDirectory : root else {
            urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist)); return
        }
        let path = url.path == "/" ? "index.html" : String(url.path.dropFirst())
        let target = base.appendingPathComponent(path).standardizedFileURL.resolvingSymlinksInPath()
        let basePath = base.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        guard target.path.hasPrefix(basePath), let data = try? Data(contentsOf: target) else {
            urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist)); return
        }
        let mime: String
        switch target.pathExtension.lowercased() {
        case "js", "mjs": mime = "application/javascript"
        case "css": mime = "text/css"
        case "html": mime = "text/html"
        case "svg": mime = "image/svg+xml"
        case "woff2": mime = "font/woff2"
        case "woff": mime = "font/woff"
        default: mime = UTType(filenameExtension: target.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        }
        urlSchemeTask.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: mime.hasPrefix("text/") || mime.contains("javascript") ? "utf-8" : nil))
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }
    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

final class DocumentTab: NSObject, NSWindowDelegate, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate, NSMenuItemValidation {
    unowned let workspace: DocumentWorkspace
    var initialDraft: Draft?
    let runsSmokeSuite: Bool

    init(workspace: DocumentWorkspace, draft: Draft?, runsSmokeSuite: Bool) {
        self.workspace = workspace
        initialDraft = draft
        self.runsSmokeSuite = runsSmokeSuite
        super.init()
    }

    var snapshot: Draft? {
        session.initialized ? Draft(content: content, savedContent: savedContent, path: fileURL?.path, name: documentName) : initialDraft
    }
    var window: NSWindow!
    var webView: WKWebView!
    var resources: ResourceHandler!
    var content = ""
    var savedContent = ""
    var fileURL: URL?
    var documentName = "开始书写.md"
    var ready = false
    var session = DocumentSession()
    private var diskCheckRequested = false
    private var pendingReload: String?
    private var diskNotice: String?
    var canUseDocument: Bool { ready && session.synchronized && pendingReload == nil }
    // smoke 使用脚本化面板选择，仍执行实际文档流程，且不触碰用户草稿。
    var smokeResponses: [NSApplication.ModalResponse] = []
    var smokeStartupChecks: [String: Bool] = [:]
    var smokeFileContextMenu: NSMenu?
    var smokeRevealedFile: URL?
    var smokeLinkedPDF: URL?
    var recoveryWork: DispatchWorkItem?
    var allowedFilePaths = Set<String>()
    var dirty: Bool { content != savedContent }
    let defaults = UserDefaults.standard
    var isSmokeTest: Bool { workspace.isSmokeTest }
    let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "moye"

    func createWindow(beside parent: DocumentTab?) {
        guard let resourceURL = Bundle.main.resourceURL else { fatalError("Missing resources") }
        resources = ResourceHandler(root: resourceURL.appendingPathComponent("Web"))
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(resources, forURLScheme: "moye")
        configuration.userContentController.add(self, name: "native")
        if isSmokeTest {
            configuration.websiteDataStore = .nonPersistent()
            if runsSmokeSuite { configureSmokeFrames(configuration) }
            configuration.userContentController.addUserScript(WKUserScript(source: "window.addEventListener('error', e => window.webkit.messageHandlers.native.postMessage({action:'error',message:e.message})); window.addEventListener('unhandledrejection', e => window.webkit.messageHandlers.native.postMessage({action:'error',message:String(e.reason)}));", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        if #available(macOS 13.3, *) { webView.isInspectable = true }
        window = DocumentWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 820), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = initialDraft?.name ?? appName
        if let draft = initialDraft { showTypesettingStatus(for: draft.content) }
        window.minSize = NSSize(width: 760, height: 560)
        window.titlebarAppearsTransparent = true
        window.delegate = self
        window.contentView = webView
        applyTheme(NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        window.tabbingIdentifier = "MoYeDocuments"
        window.tabbingMode = .preferred
        window.isReleasedWhenClosed = false
        if let parent = parent {
            parent.window.addTabbedWindow(window, ordered: .above)
        } else {
            window.setFrameAutosaveName("MoYeMainWindow")
            if !window.setFrameUsingName("MoYeMainWindow") { window.center() }
        }
        workspace.select(self)
        if runsSmokeSuite {
            newDocument()
            load("不应载入的初始内容", url: nil, name: "不应出现.md")
            smokeStartupChecks["startupCommandsBlocked"] = content.isEmpty && !session.initialized && !save() && !windowShouldClose(window)
            smokeStartupChecks["startupDraftWriteBlocked"] = !persistDraft()
            smokeStartupChecks["startupQuitPreservesDraft"] = workspace.applicationShouldTerminate(NSApp) == .terminateNow
        }
        webView.load(URLRequest(url: URL(string: "moye://app/index.html")!))
        if runsSmokeSuite {
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self = self, !self.ready else { return }
                self.webView.evaluateJavaScript("JSON.stringify({state:document.readyState,url:location.href,editor:!!window.moye,body:document.body?.innerText?.slice(0,400),scripts:[...document.scripts].map(s=>s.src)})") { value, error in
                    self.finishSmokeTest(["passed": false, "error": "Editor readiness timeout", "diagnostic": value as? String ?? error?.localizedDescription ?? "No response"])
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in self?.finishSmokeTest(["passed": false, "error": "Integration test timeout"]) }
        }
    }

    func makeMenus() {
        let main = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            main.addItem(item)
            let menu = NSMenu(title: title); item.submenu = menu; return menu
        }
        func add(_ menu: NSMenu, _ title: String, _ selector: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command) {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            if selector != nil { item.target = self }
            menu.addItem(item)
        }
        let app = submenu(appName)
        add(app, "关于 \(appName)", #selector(about))
        app.addItem(.separator())
        let services = NSMenuItem(title: "服务", action: nil, keyEquivalent: "")
        services.submenu = NSMenu(title: "服务"); app.addItem(services); NSApp.servicesMenu = services.submenu
        app.addItem(.separator())
        let hide = NSMenuItem(title: "隐藏 \(appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"); app.addItem(hide)
        let hideOthers = NSMenuItem(title: "隐藏其他", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h"); hideOthers.keyEquivalentModifierMask = [.command, .option]; app.addItem(hideOthers)
        app.addItem(.separator())
        app.addItem(NSMenuItem(title: "退出 \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        let file = submenu("文件")
        add(file, "新建", #selector(newDocument), "n")
        add(file, "新建标签页", #selector(newDocument), "t")
        add(file, "打开…", #selector(openDocument), "o")
        add(file, "打开文件夹…", #selector(openFolder), "o", [.command, .shift])
        file.addItem(.separator())
        add(file, "保存", #selector(saveDocument), "s")
        add(file, "另存为…", #selector(saveAs), "s", [.command, .shift])
        file.addItem(.separator())
        add(file, "导出 HTML…", #selector(exportHTML))
        add(file, "导出 PDF…", #selector(exportPDF))
        add(file, "打印…", #selector(printDocument), "p")
        file.addItem(.separator())
        add(file, "关闭当前标签页", #selector(closeWindow), "w")
        let edit = submenu("编辑")
        // 由系统响应链处理撤销和剪贴板，兼容 WebKit 与中文输入法。
        for (title, action, key) in [("撤销", "undo:", "z"), ("重做", "redo:", "Z"), ("剪切", "cut:", "x"), ("复制", "copy:", "c"), ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
            let item = NSMenuItem(title: title, action: Selector(action), keyEquivalent: key)
            if title == "重做" { item.keyEquivalentModifierMask = [.command, .shift] }
            edit.addItem(item)
            if title == "重做" || title == "粘贴" { edit.addItem(.separator()) }
        }
        edit.addItem(.separator())
        add(edit, "查找…", #selector(find), "f")
        add(edit, "查找下一个", #selector(findNextItem), "g")
        let format = submenu("格式")
        add(format, "粗体", #selector(bold), "b")
        add(format, "斜体", #selector(italic), "i")
        add(format, "链接", #selector(link), "k")
        let view = submenu("显示")
        add(view, "源码模式", #selector(sourceMode), "/")
        add(view, "显示 / 隐藏侧边栏", #selector(sidebar), "l", [.command, .shift])
        add(view, "专注模式", #selector(focusMode), "f", [.command, .shift])
        add(view, "打字机模式", #selector(typewriter))
        add(view, "切换明暗主题", #selector(theme))
        view.addItem(.separator())
        add(view, "放大文字", #selector(zoomIn), "+")
        add(view, "缩小文字", #selector(zoomOut), "-")
        add(view, "实际大小", #selector(zoomReset), "0")
        let full = NSMenuItem(title: "进入全屏幕", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f"); full.keyEquivalentModifierMask = [.command, .control]; view.addItem(full)
        let windows = submenu("窗口"); NSApp.windowsMenu = windows
        windows.addItem(NSMenuItem(title: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windows.addItem(NSMenuItem(title: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
        let helpMenu = submenu("帮助"); NSApp.helpMenu = helpMenu
        add(helpMenu, "快捷键与使用说明", #selector(help))
        NSApp.mainMenu = main
    }

    func call(_ function: String, _ arguments: [Any] = [], completion: ((Any?, Error?) -> Void)? = nil) {
        guard ready else { return }
        let serialized = arguments.map { argument -> String in
            guard let data = try? JSONSerialization.data(withJSONObject: argument, options: [.fragmentsAllowed]), let string = String(data: data, encoding: .utf8) else { return "null" }
            return string
        }.joined(separator: ",")
        webView.evaluateJavaScript("window.moye.\(function)(\(serialized))", completionHandler: completion)
    }

    func command(_ name: String) { call("command", [name]) }
    func state(_ status: String? = nil) {
        window.title = "\(documentName) — \(appName)"
        window.tab.title = documentName
        window.isDocumentEdited = dirty
        window.representedURL = fileURL
        var data: [String: Any] = ["name": documentName, "dirty": dirty, "path": fileURL?.path ?? ""]
        if let message = status ?? diskNotice { data["status"] = message }
        call("state", [data])
    }

    private func showTypesettingStatus(for text: String) {
        window.subtitle = text.utf8.count >= 128 * 1024 ? "正在排版文档…" : ""
    }

    func load(_ text: String, url: URL?, name: String, recovered: Bool = false) {
        guard ready else { return }
        recoveryWork?.cancel()
        pendingReload = nil
        diskNotice = nil
        let generation = session.beginLoad()
        showTypesettingStatus(for: text)
        content = text
        if !recovered { savedContent = text }
        fileURL = url; documentName = name
        resources.documentDirectory = url?.deletingLastPathComponent()
        call("load", [["content": text, "path": url?.path ?? "", "name": name, "dirty": dirty, "recovered": recovered, "generation": generation]]) { [weak self] _, error in
            guard let self = self, self.ready, self.session.generation == generation else { return }
            self.window.subtitle = ""
            if let error = error {
                self.state("编辑器载入失败，草稿已保留")
                self.showError("无法载入文档", error.localizedDescription)
                return
            }
            self.session.finishLoad(generation)
            self.checkDiskIfRequested()
            self.workspace.drainPendingURLs()
        }
        state(recovered ? "已恢复上次草稿" : nil)
        persistDraft()
    }

    func discardChanges() {
        // 载入操作同时清空两种编辑模式的撤销历史，并使旧代次的 change 消息失效。
        load(savedContent, url: fileURL, name: documentName)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let documentActions: [Selector] = [#selector(newDocument), #selector(openDocument), #selector(openFolder), #selector(saveDocument), #selector(saveAs), #selector(exportHTML), #selector(exportPDF), #selector(printDocument), #selector(closeWindow)]
        guard let action = menuItem.action else { return true }
        return !documentActions.contains(action) || canUseDocument
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if isSmokeTest { print("Bridge: \(message.frameInfo.request.url?.absoluteString ?? "nil")"); fflush(stdout) }
        guard message.frameInfo.isMainFrame, message.frameInfo.request.url?.host == "app",
              let payload = message.body as? [String: Any], let action = payload["action"] as? String else { return }
        switch action {
        case "ready":
            ready = true
            workspace.sendFiles(to: self)
            call("sidebar", [workspace.sidebarPanel, workspace.sidebarHidden])
            applyTheme(payload["dark"] as? Bool ?? false)
            if runsSmokeSuite && !session.initialized { runSmokeTest(); return }
            if session.initialized {
                // Web 内容进程重启时优先使用原生内存快照，不能让磁盘草稿倒退当前编辑。
                load(content, url: fileURL, name: documentName, recovered: true)
            } else if let draft = initialDraft {
                initialDraft = nil
                savedContent = draft.savedContent
                load(draft.content, url: draft.path.map { URL(fileURLWithPath: $0) }, name: draft.name, recovered: draft.isDirty)
            } else {
                load(payload["welcome"] as? String ?? "", url: nil, name: "开始书写.md")
            }
        case "change":
            guard ready, let generation = payload["generation"] as? Int, session.acceptsChange(generation),
                  let text = payload["content"] as? String else { return }
            content = text; state(diskNotice ?? "草稿正在暂存…"); scheduleDraft()
            if !dirty && diskNotice != nil { requestDiskCheck() }
        case "diskReloaded":
            guard ready, let generation = payload["generation"] as? Int,
                  generation == session.generation + 1, let disk = pendingReload else { return }
            pendingReload = nil
            diskNotice = nil
            content = disk
            savedContent = disk
            let loaded = session.beginLoad()
            session.finishLoad(loaded)
            state("已刷新磁盘版本")
            persistDraft()
            checkDiskIfRequested()
            workspace.drainPendingURLs()
        case "checkDisk":
            if payload["generation"] as? Int == session.generation { requestDiskCheck() }
        case "new": newDocument()
        case "open": openDocument()
        case "openFolder": openFolder()
        case "sidebarState":
            if let panel = payload["panel"] as? String, let hidden = payload["hidden"] as? Bool {
                workspace.setSidebar(panel: panel, hidden: hidden)
            }
        case "openPath":
            if let path = payload["path"] as? String, allowedFilePaths.contains(path) { open(URL(fileURLWithPath: path)) }
        case "openLocalLink":
            guard canUseDocument, let generation = payload["generation"] as? Int,
                  session.acceptsChange(generation), let href = payload["href"] as? String else { return }
            openLocalLink(href)
        case "fileContextMenu": showFileContextMenu(payload)
        case "save": saveDocument()
        case "saveAs": saveAs()
        case "exportHTML": exportHTML()
        case "exportPDF": exportPDF()
        case "theme": applyTheme(payload["dark"] as? Bool ?? false)
        case "error":
            let message = payload["message"] as? String ?? "未知错误"
            if isSmokeTest { finishSmokeTest(["passed": false, "error": message]) }
            else { showError("编辑器启动失败", message) }
        default: break
        }
    }

    func applyTheme(_ dark: Bool) {
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        // 和 Web 的 --paper 一致，避免原生标题栏和未加载区域露出不同底色。
        window.backgroundColor = dark
            ? NSColor(srgbRed: 38.0 / 255, green: 38.0 / 255, blue: 36.0 / 255, alpha: 1)
            : NSColor(srgbRed: 250.0 / 255, green: 249.0 / 255, blue: 245.0 / 255, alpha: 1)
        webView.underPageBackgroundColor = window.backgroundColor
    }

    func scheduleDraft() {
        recoveryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if self.persistDraft() { self.state(self.diskNotice ?? (self.dirty ? "草稿已暂存" : nil)) }
        }
        recoveryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    @discardableResult func persistDraft() -> Bool {
        guard session.initialized else { return false }
        guard !isSmokeTest else { return true }
        do {
            try workspace.persist()
            return true
        } catch { state("草稿暂存失败，请按 ⌘S 保存"); return false }
    }

    enum UnsavedDecision { case unchanged, saved, discard, cancel }

    func unsavedDecision() -> UnsavedDecision {
        guard canUseDocument else { return .cancel }
        guard dirty else { return .unchanged }
        persistDraft()
        let alert = NSAlert()
        alert.messageText = "要保存对“\(documentName)”的修改吗？"
        alert.informativeText = "保存后再继续，或选择不保存以放弃这次修改。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "不保存")
        switch present(alert) {
        case .alertFirstButtonReturn: return save() ? .saved : .cancel
        case .alertThirdButtonReturn: return .discard
        default: return .cancel
        }
    }

    func confirmUnsaved() -> Bool {
        switch unsavedDecision() {
        case .cancel: return false
        case .discard: discardChanges(); return true
        case .unchanged, .saved: return true
        }
    }

    @objc func newDocument() {
        guard canUseDocument else { return }
        workspace.createTab(Draft(content: "", savedContent: "", path: nil, name: "未命名.md"), beside: self)
    }

    @objc func openDocument() {
        guard canUseDocument else { return }
        let panel = NSOpenPanel()
        panel.title = "打开 Markdown 文件"
        panel.allowedContentTypes = [.plainText, UTType(filenameExtension: "md") ?? .plainText, UTType(filenameExtension: "markdown") ?? .plainText]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { open(url) }
    }

    func openLocalLink(_ href: String) {
        do {
            switch try LocalDocumentLink.resolve(href, from: fileURL) {
            case .markdown(let url):
                open(url)
            case .pdf(let url):
                if isSmokeTest { smokeLinkedPDF = url; return }
                let workspace = NSWorkspace.shared
                guard let reader = workspace.urlForApplication(toOpen: .pdf) else {
                    showError("无法打开 PDF", "系统没有设置 PDF 阅读器。")
                    return
                }
                workspace.open([url], withApplicationAt: reader, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                    if let error = error { DispatchQueue.main.async { self.showError("无法打开 PDF", error.localizedDescription) } }
                }
            }
        } catch { showError("无法打开本地链接", error.localizedDescription) }
    }

    func isCurrentFile(_ url: URL) -> Bool {
        guard let current = fileURL ?? initialDraft?.path.map({ URL(fileURLWithPath: $0) }) else { return false }
        if current == url { return true }
        guard let targetID = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
              let currentID = try? current.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier else { return false }
        return targetID.isEqual(currentID)
    }

    func requestDiskCheck() {
        guard !diskCheckRequested else { return }
        diskCheckRequested = true
        DispatchQueue.main.async { [weak self] in self?.checkDiskIfRequested() }
    }

    private func checkDiskIfRequested() {
        guard diskCheckRequested, canUseDocument else { return }
        diskCheckRequested = false
        guard let url = fileURL else { return }
        let disk: String
        do {
            var target = url
            target.removeAllCachedResourceValues()
            guard try target.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                setDiskNotice("磁盘文件不可读，已保留当前内容")
                return
            }
            disk = try String(contentsOf: target, encoding: .utf8)
        } catch {
            setDiskNotice("无法读取磁盘文件，已保留当前内容")
            return
        }
        guard !disk.utf8.elementsEqual(savedContent.utf8) else { setDiskNotice(nil); return }
        guard !dirty else { setDiskNotice("磁盘文件已更改，已保留本地草稿"); return }

        // WebKit 可能已接受键入，但 change 尚在路上。由同一消息队列确认替换后再前移基线。
        let generation = session.generation
        pendingReload = disk
        call("reload", [disk, savedContent, generation]) { [weak self] result, error in
            guard let self = self, self.ready, self.session.generation == generation,
                  self.pendingReload != nil, result as? Bool != true else { return }
            self.pendingReload = nil
            if error != nil {
                self.load(self.content, url: self.fileURL, name: self.documentName, recovered: true)
                self.setDiskNotice("无法刷新磁盘版本，已保留当前内容")
                return
            }
            self.setDiskNotice("磁盘文件已更改，已保留本地草稿")
            self.checkDiskIfRequested()
            self.workspace.drainPendingURLs()
        }
    }

    private func setDiskNotice(_ message: String?) {
        guard diskNotice != message else { return }
        diskNotice = message
        state()
    }

    func open(_ url: URL) {
        if let existing = workspace.tabs.first(where: { $0.isCurrentFile(url) }) {
            workspace.select(existing)
            return
        }
        guard canUseDocument else {
            workspace.pendingURLs.append(url)
            return
        }
        do {
            // URL 可能来自已枚举的文件列表，重新读取当前文件的类型和大小。
            var target = url
            target.removeAllCachedResourceValues()
            let values = try target.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true else { throw NSError(domain: "MoYe", code: 1, userInfo: [NSLocalizedDescriptionKey: "请选择一个文件。"] ) }
            if DocumentCapacity.needsWarning(byteCount: values.fileSize ?? 0), !confirmLargeDocument() { return }
            let text = try String(contentsOf: url, encoding: .utf8)
            let draft = Draft(content: text, savedContent: text, path: url.path, name: url.lastPathComponent)
            workspace.createTab(draft, beside: workspace.activeTab ?? self)
            if !isSmokeTest {
                var recent = defaults.stringArray(forKey: "recentFiles") ?? []
                recent.removeAll { $0 == url.path }; recent.insert(url.path, at: 0)
                defaults.set(Array(recent.prefix(30)), forKey: "recentFiles")
            }
            if !isSmokeTest { NSDocumentController.shared.noteNewRecentDocumentURL(url) }
            workspace.refreshFiles()
        } catch { showError("无法打开文件", error.localizedDescription) }
    }

    @objc func openFolder() {
        guard canUseDocument else { return }
        let panel = NSOpenPanel(); panel.title = "选择 Markdown 文件夹"
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        workspace.showFolder(url)
    }

    func showFileContextMenu(_ payload: [String: Any]) {
        guard canUseDocument, let path = payload["path"] as? String, allowedFilePaths.contains(path),
              let x = payload["x"] as? CGFloat, let y = payload["y"] as? CGFloat else { return }
        let bounds = webView.bounds
        let point = NSPoint(x: bounds.minX + x, y: webView.isFlipped ? bounds.minY + y : bounds.maxY - y)
        guard bounds.contains(point) else { return }

        let menu = NSMenu()
        let item = NSMenuItem(title: "在 Finder 中显示", action: #selector(revealFileInFinder(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = path
        menu.addItem(item)
        if isSmokeTest { smokeFileContextMenu = menu; return }
        menu.popUp(positioning: nil, at: point, in: webView)
    }

    @objc func revealFileInFinder(_ sender: NSMenuItem) {
        guard canUseDocument, let path = sender.representedObject as? String, allowedFilePaths.contains(path) else { return }
        let url = URL(fileURLWithPath: path)
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            call("toast", ["文件已移动、删除或不可用"])
            workspace.refreshFiles()
            return
        }
        if isSmokeTest { smokeRevealedFile = url; return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc func saveDocument() { _ = save() }
    @objc func saveAs() { _ = save(forcePanel: true) }

    func confirmLargeDocument() -> Bool {
        let alert = NSAlert()
        alert.messageText = "文档已达到 20 MiB"
        alert.informativeText = "较大的文档（尤其是内嵌图片）可能使排版和编辑变慢。可以继续打开或保存；应用不会截断内容。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "继续")
        return present(alert) == .alertSecondButtonReturn
    }

    @discardableResult func save(forcePanel: Bool = false) -> Bool {
        guard canUseDocument else { return false }
        var destination = fileURL
        if forcePanel || destination == nil {
            let panel = NSSavePanel(); panel.title = "保存 Markdown"
            panel.nameFieldStringValue = documentName == "开始书写.md" ? "未命名.md" : documentName
            panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
            panel.canCreateDirectories = true
            panel.directoryURL = fileURL?.deletingLastPathComponent()
            guard panel.runModal() == .OK else { return false }
            destination = panel.url
        }
        guard let url = destination else { return false }
        if workspace.tabs.contains(where: { $0 !== self && $0.isCurrentFile(url) }) {
            showError("无法保存到此文件", "另一个标签页已打开这个文件，请选择其他位置。")
            return false
        }
        if DocumentCapacity.needsSaveWarning(content: content, savedContent: savedContent, newDestination: url != fileURL), !confirmLargeDocument() { return false }
        if url == fileURL {
            let baseline = DiskBaseline.inspect(url, savedContent: savedContent)
            if baseline != .unchanged {
                let alert = NSAlert()
                switch baseline {
                case .modified:
                    alert.messageText = "文件已被其他应用修改"
                    alert.informativeText = "“\(url.lastPathComponent)”在磁盘上的内容已经变化。覆盖会替换外部修改，也可以取消后另存为。"
                case .missing:
                    alert.messageText = "原文件已不存在"
                    alert.informativeText = "无法确认“\(url.lastPathComponent)”的原保存内容。继续会在原位置重新创建文件，也可以取消后另存为。"
                case .unreadable(let reason):
                    alert.messageText = "无法检查原文件内容"
                    alert.informativeText = "不能确认“\(url.lastPathComponent)”是否已被外部修改。覆盖会替换磁盘文件，也可以取消后另存为。\n\n\(reason)"
                case .unchanged: break
                }
                alert.addButton(withTitle: "取消"); alert.addButton(withTitle: "覆盖保存")
                guard present(alert) == .alertSecondButtonReturn else { return false }
            }
        }
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            diskNotice = nil
            savedContent = content; fileURL = url; documentName = url.lastPathComponent
            resources.documentDirectory = url.deletingLastPathComponent()
            persistDraft(); state("文件已保存")
            if !isSmokeTest {
                var recent = defaults.stringArray(forKey: "recentFiles") ?? []
                recent.removeAll { $0 == url.path }; recent.insert(url.path, at: 0)
                defaults.set(Array(recent.prefix(30)), forKey: "recentFiles")
            }
            workspace.refreshFiles()
            call("toast", ["已保存 · \(documentName)"])
            return true
        } catch { showError("保存失败", error.localizedDescription); return false }
    }

    var smokeExportURL: URL?
    private func exportDestination(_ type: UTType, extension suffix: String) -> URL? {
        guard canUseDocument else { return nil }
        if isSmokeTest { return smokeExportURL }
        let panel = NSSavePanel()
        panel.title = "导出 " + suffix.uppercased()
        panel.nameFieldStringValue = (documentName as NSString).deletingPathExtension + "." + suffix
        panel.allowedContentTypes = [type]
        return panel.runModal() == .OK ? panel.url : nil
    }

    @objc func exportHTML() {
        guard let url = exportDestination(.html, extension: "html") else { return }
        Task { @MainActor in
            do { try await writeExportedHTML(to: url); call("toast", ["HTML 已导出"]) }
            catch { showError("导出失败", error.localizedDescription) }
        }
    }

    @MainActor func writeExportedHTML(to url: URL) async throws {
        let directory = resources.documentDirectory, generation = session.generation
        let packet = try await webView.callAsyncJavaScript("return window.moye.exportHTML(marker)",
            arguments: ["marker": "moye-image-" + UUID().uuidString], in: nil, contentWorld: .page)
        guard generation == session.generation, let fields = packet as? [String: Any],
              let parts = fields["parts"] as? [String], let sources = fields["sources"] as? [String] else {
            throw CocoaError(.fileWriteUnknown)
        }
        try await Task.detached {
            let html = try PortableHTML.render(parts: parts, sources: sources, directory: directory)
            try html.write(to: url, atomically: true, encoding: .utf8)
        }.value
    }

    @MainActor func runExportRegressionChecks(in directory: URL) async throws -> [String: Bool] {
        let fm = FileManager.default
        let source = directory.appendingPathComponent("assets-" + UUID().uuidString), output = directory.appendingPathComponent("portable-" + UUID().uuidString)
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try fm.createDirectory(at: output, withIntermediateDirectories: true)
        let figure = source.appendingPathComponent("本地 图.png"), outside = output.appendingPathComponent("outside.png")
        try fm.copyItem(at: resources.root.appendingPathComponent("moye-mark.png"), to: figure)
        try fm.copyItem(at: figure, to: outside)
        try fm.createSymbolicLink(at: source.appendingPathComponent("escape.png"), withDestinationURL: outside)
        let markdown = "Inline $E=mc^2$ end.\n\n$$\n\\frac{1}{2}+\\sqrt{x}\n$$\n\n![图](本地%20图.png)\n\n```text\n$notMath$\n```"
        let fixture = source.appendingPathComponent("sample.md")
        try markdown.write(to: fixture, atomically: true, encoding: .utf8)
        load(markdown, url: fixture, name: fixture.lastPathComponent)
        let htmlURL = output.appendingPathComponent("offline.html"), pdfURL = output.appendingPathComponent("math.pdf")
        try await writeExportedHTML(to: htmlURL)
        let raw = try await webView.evaluateJavaScript("window.moye.exportHTML()") as? String ?? ""
        try await PDFExporter(resources: resources).render(html: raw, to: pdfURL)
        try fm.removeItem(at: figure)
        let reader = WKWebView(frame: NSRect(x: 0, y: 0, width: 700, height: 800))
        reader.loadFileURL(htmlURL, allowingReadAccessTo: output)
        var loaded = false
        for _ in 0..<80 {
            loaded = (try? await reader.evaluateJavaScript("document.readyState==='complete' && document.images[0]?.naturalWidth===128") as? Bool) == true
            if loaded { break }; try await Task.sleep(nanoseconds: 25_000_000)
        }
        var checks = ["relocatedHTMLImage": loaded]
        checks["offlineMathLayout"] = try await reader.evaluateJavaScript("""
          (() => {
            const [sup, frac, root] = ['msup','mfrac','msqrt'].map(s => document.querySelector(s));
            const top = el => el.getBoundingClientRect().top;
            return document.querySelectorAll('math').length === 2 && !document.querySelector('.katex-html') &&
              !!sup && top(sup.lastElementChild) < top(sup.firstElementChild) &&
              !!frac && top(frac.firstElementChild) < top(frac.lastElementChild) && !!root &&
              document.querySelector('pre code')?.textContent === '$notMath$';
          })()
          """) as? Bool == true
        let pdf = PDFDocument(url: pdfURL), text = pdf?.string ?? ""
        // 实际 PDF 字符位置（PDF 原点在左下角），而非仅检查 HTML 源串。
        func bounds(_ glyph: String) -> [CGRect] {
            guard let pdf = pdf, let page = pdf.page(at: 0) else { return [] }
            return pdf.findString(glyph, withOptions: []).map { $0.bounds(for: page) }
        }
        let equal = bounds("="), twos = bounds("2"), one = bounds("1")
        checks["pdfMathLayout"] = equal.count == 1 && twos.count == 2 && one.count == 1 &&
            twos.contains { $0.midY > equal[0].midY } && twos.contains { abs($0.minX - one[0].minX) < 3 && $0.midY < one[0].midY } &&
            bounds("√").count == 1 && !text.contains("\\frac") && !text.contains("\\sqrt")
        try "not an image".write(to: source.appendingPathComponent("fake.png"), atomically: true, encoding: .utf8)
        let forbidden = ["fake.png", "escape.png", "../\(output.lastPathComponent)/outside.png", outside.path, outside.absoluteString, "//example.invalid/image.png"]
        checks["exportImageBoundary"] = try PortableHTML.render(parts: Array(repeating: "|", count: forbidden.count + 1), sources: forbidden, directory: source) == String(repeating: "|", count: forbidden.count + 1)
        return checks
    }

    func printInfo() -> NSPrintInfo {
        let info = NSPrintInfo.shared.copy() as! NSPrintInfo
        info.paperSize = NSSize(width: 595.28, height: 841.89)
        info.topMargin = 44; info.bottomMargin = 44; info.leftMargin = 48; info.rightMargin = 48
        info.horizontalPagination = .fit; info.verticalPagination = .automatic
        info.isVerticallyCentered = false
        return info
    }

    @objc func exportPDF() {
        guard let url = exportDestination(.pdf, extension: "pdf") else { return }
        Task { @MainActor in
            do {
                call("toast", ["正在排版 PDF…"])
                guard let html = try await webView.evaluateJavaScript("window.moye.exportHTML()") as? String else { return }
                try await PDFExporter(resources: resources).render(html: html, to: url)
                call("toast", ["PDF 已导出"])
            } catch { showError("PDF 导出失败", error.localizedDescription) }
        }
    }

    @objc func printDocument() {
        guard canUseDocument else { return }
        Task { @MainActor in
            do {
                guard let html = try await webView.evaluateJavaScript("window.moye.exportHTML()") as? String else { return }
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("moye-print-\(UUID().uuidString).pdf")
                try await PDFExporter(resources: resources).render(html: html, to: url)
                guard let pdf = PDFDocument(url: url), let operation = pdf.printOperation(for: printInfo(), scalingMode: .pageScaleToFit, autoRotate: true) else { return }
                operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
            } catch { showError("打印失败", error.localizedDescription) }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        if url.scheme == "moye", url.host == "app", url.path == "/index.html", navigationAction.navigationType != .linkActivated {
            decisionHandler(.allow); return
        }
        if navigationAction.navigationType == .linkActivated, ["https", "http", "mailto"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url, ["https", "http", "mailto"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
        return nil
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.beginSheetModal(for: window) { response in completionHandler(response == .OK ? panel.urls : nil) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false; session.editorTerminated(); persistDraft()
        requestDiskCheck()
        webView.reload()
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if isSmokeTest { print("Navigation finished: \(webView.url?.absoluteString ?? "nil")"); fflush(stdout) }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if isSmokeTest { finishSmokeTest(["passed": false, "error": error.localizedDescription]) }
    }

    func windowDidBecomeKey(_ notification: Notification) { workspace.didSelect(self) }
    func windowShouldClose(_ sender: NSWindow) -> Bool { confirmUnsaved() }
    func windowWillClose(_ notification: Notification) {
        recoveryWork?.cancel()
        ready = false
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "native")
        webView.stopLoading()
        workspace.closed(self)
    }

    @discardableResult func present(_ alert: NSAlert) -> NSApplication.ModalResponse {
        if isSmokeTest {
            print("Smoke alert: \(alert.messageText)"); fflush(stdout)
            guard !smokeResponses.isEmpty else {
                finishSmokeTest(["passed": false, "error": "Unexpected alert: \(alert.messageText)"])
                return .abort
            }
            return smokeResponses.removeFirst()
        }
        return alert.runModal()
    }

    func showError(_ title: String, _ message: String) {
        let alert = NSAlert(); alert.alertStyle = .warning; alert.messageText = title; alert.informativeText = message; present(alert)
    }
    @objc func about() {
        NSApp.orderFrontStandardAboutPanel(options: [.applicationName: appName, .applicationVersion: "0.1.0", .version: "1", .credits: NSAttributedString(string: "让想法，自然成文。\n原生 macOS Markdown 编辑器\n编辑引擎：Milkdown / ProseMirror / CodeMirror")])
    }
    @objc func closeWindow() { window.performClose(nil) }
    @objc func sourceMode() { command("source") }
    @objc func sidebar() { command("sidebar") }
    @objc func focusMode() { command("focus") }
    @objc func typewriter() { command("typewriter") }
    @objc func theme() { command("theme") }
    @objc func find() { command("find") }
    @objc func findNextItem() { command("findNext") }
    @objc func zoomIn() { command("zoomIn") }
    @objc func zoomOut() { command("zoomOut") }
    @objc func zoomReset() { command("zoomReset") }
    @objc func bold() { command("bold") }
    @objc func italic() { command("italic") }
    @objc func link() { command("link") }
    @objc func help() { command("help") }

    // 在真实 WKWebView 中验证编辑、桥接、文件保存、打印和离线资源。
    func runSmokeTest() {
        Task { @MainActor in
            let frames = Task { @MainActor in
                while !Task.isCancelled {
                    _ = try? await webView.evaluateJavaScript("window.__moyeSmokeFrame(); true")
                    try? await Task.sleep(nanoseconds: 32_000_000)
                }
            }
            defer { frames.cancel() }
            do {
                let fixture = "# 集成测试\n\n中文 **粗体** 与 *斜体*。\n\n## 第二节\n\n- [x] 完成任务\n\n```swift\nlet value = 42\n```\n\n| 列一 | 列二 |\n| --- | --- |\n| A | B |\n"
                let testDirectory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MOYE_SMOKE_RESULT"] ?? "/tmp/moye-smoke-result.json").deletingLastPathComponent()
                var checks = smokeStartupChecks
                load(fixture, url: nil, name: "集成测试.md")
                try await Task.sleep(nanoseconds: 500_000_000)
                let initialJSON = try await webView.evaluateJavaScript("JSON.stringify(window.moye.debugState())") as? String ?? "{}"
                let initial = try JSONSerialization.jsonObject(with: Data(initialJSON.utf8)) as? [String: Any] ?? [:]
                checks["editorReady"] = initial["editor"] as? Bool == true
                checks["outline"] = initial["headings"] as? Int == 2
                checks["loadPreservesMarkdown"] = (initial["markdown"] as? String == fixture) && !dirty
                let webBranding = try await webView.evaluateJavaScript("document.querySelector('.brand > span').textContent === 'moye' && document.title.endsWith(' — moye')") as? Bool == true
                checks["moyeBranding"] = webBranding && appName == "moye" && window.title.hasSuffix(" — moye")
                checks["brandIconsLoaded"] = try await webView.evaluateJavaScript("Array.from(document.querySelectorAll('img.brand-mark, img.dialog-logo')).filter(img => img.complete && img.naturalWidth === 128).length === 2") as? Bool == true
                let systemDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                let initialTheme = try await webView.evaluateJavaScript("document.documentElement.dataset.theme") as? String
                checks["themeDefaultsToSystem"] = initialTheme == (systemDark ? "dark" : "light")

                command("source")
                try await Task.sleep(nanoseconds: 150_000_000)
                checks["sourceMode"] = try await webView.evaluateJavaScript("window.moye.debugState().sourceMode") as? Bool == true
                _ = try await webView.evaluateJavaScript("document.querySelector('#source-editor .cm-content').focus(); document.execCommand('selectAll'); document.execCommand('insertText', false, '# 修改后的文档\\n\\n中文输入与即时保存。\\n')")
                try await Task.sleep(nanoseconds: 150_000_000)
                checks["sourceEditReachesNative"] = content.contains("修改后的文档") && dirty
                let sourceContent = content
                command("source")
                try await Task.sleep(nanoseconds: 250_000_000)
                checks["modeSwitchPreservesMarkdown"] = content == sourceContent
                _ = try await webView.evaluateJavaScript("document.querySelector('.ProseMirror').focus(); document.execCommand('selectAll'); document.execCommand('insertText', false, '即时编辑与保存验证')")
                try await Task.sleep(nanoseconds: 120_000_000)
                checks["richEditReachesNative"] = content.contains("即时编辑与保存验证")
                let testFile = testDirectory.appendingPathComponent("smoke-saved.md")
                try savedContent.write(to: testFile, atomically: true, encoding: .utf8)
                fileURL = testFile
                let saved = save()
                let savedText = try String(contentsOf: testFile, encoding: .utf8)
                checks["nativeSave"] = saved && savedText == content && !dirty
                checks.merge(try await runEditingRegressionChecks()) { _, latest in latest }
                checks.merge(try await runDocumentSafetyChecks(in: testDirectory)) { _, latest in latest }
                checks.merge(try await runFinderMenuChecks(in: testDirectory)) { _, latest in latest }
                checks.merge(try await runLocalLinkChecks(in: testDirectory)) { _, latest in latest }
                checks.merge(try await runExportRegressionChecks(in: testDirectory)) { _, latest in latest }
                if let project = ProcessInfo.processInfo.environment["MOYE_READER_QA_ROOT"] {
                    checks.merge(try await runReaderChecks(project: URL(fileURLWithPath: project), output: testDirectory)) { _, latest in latest }
                }
                checks.merge(try await runExternalReloadChecks(in: testDirectory)) { _, latest in latest }

                load(fixture, url: nil, name: "集成测试.md")
                try await Task.sleep(nanoseconds: 200_000_000)
                let html = try await webView.evaluateJavaScript("window.moye.exportHTML()") as? String ?? ""
                checks["htmlExport"] = html.contains("<table>") && html.contains("<strong>") && html.contains("data-language=\"swift\"")
                try html.write(to: testDirectory.appendingPathComponent("smoke-export.html"), atomically: true, encoding: .utf8)

                let pdfURL = testDirectory.appendingPathComponent("smoke-export.pdf")
                try await PDFExporter(resources: resources).render(html: html, to: pdfURL)
                let pdf = PDFDocument(url: pdfURL)
                checks["pdfExport"] = pdf?.pageCount == 1 && ((try? Data(contentsOf: pdfURL))?.count ?? 0) < 2_000_000
                let longHTML = html.replacingOccurrences(of: "</body>", with: (1...120).map { "<p>分页段落 \($0)：中文排版与多页导出验证，保留完整正文。</p>" }.joined() + "</body>")
                let longPDFURL = testDirectory.appendingPathComponent("smoke-multipage.pdf")
                try await PDFExporter(resources: resources).render(html: longHTML, to: longPDFURL)
                let longPDF = PDFDocument(url: longPDFURL)
                checks["multipagePDF"] = (longPDF?.pageCount ?? 0) > 2 && (longPDF?.pageCount ?? 0) < 12 && (longPDF?.string?.contains("120") == true)

                let welcomeText = try await webView.evaluateJavaScript("window.__moyeWelcome || ''") as? String ?? ""
                if !welcomeText.isEmpty { load(welcomeText, url: nil, name: "开始书写.md") }
                _ = try await webView.evaluateJavaScript("if (document.documentElement.dataset.theme === 'dark') window.moye.command('theme'); document.querySelector('#editor-scroll').scrollTop = 0; document.activeElement.blur(); document.querySelector('#toast').style.display = 'none'; const style=document.createElement('style'); style.textContent='.ProseMirror{caret-color:transparent!important}.prosemirror-virtual-cursor{display:none!important}'; document.head.append(style); true")
                try await Task.sleep(nanoseconds: 200_000_000)
                checks["lightThemePalette"] = try await webView.evaluateJavaScript("getComputedStyle(document.querySelector('.workspace')).backgroundColor === 'rgb(250, 249, 245)' && getComputedStyle(document.querySelector('.sidebar')).backgroundColor === 'rgb(240, 238, 230)'") as? Bool == true
                let image = try await webView.takeSnapshot(configuration: nil)
                if let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff), let png = bitmap.representation(using: .png, properties: [:]) {
                    try png.write(to: testDirectory.appendingPathComponent("preview-light.png"))
                }
                _ = try await webView.evaluateJavaScript("window.moye.command('theme'); true")
                try await Task.sleep(nanoseconds: 100_000_000)
                checks["darkThemePalette"] = try await webView.evaluateJavaScript("getComputedStyle(document.querySelector('.workspace')).backgroundColor === 'rgb(38, 38, 36)' && getComputedStyle(document.querySelector('.sidebar')).backgroundColor === 'rgb(31, 30, 27)'") as? Bool == true
                checks["themeChoicePersisted"] = try await webView.evaluateJavaScript("localStorage.getItem('moye-theme') === 'dark'") as? Bool == true
                checks["nativeThemeSynced"] = window.appearance?.name == .darkAqua
                let darkImage = try await webView.takeSnapshot(configuration: nil)
                if let tiff = darkImage.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff), let png = bitmap.representation(using: .png, properties: [:]) {
                    try png.write(to: testDirectory.appendingPathComponent("preview-dark.png"))
                }
                finishSmokeTest(["passed": checks.values.allSatisfy { $0 }, "checks": checks])
            } catch { finishSmokeTest(["passed": false, "error": error.localizedDescription]) }
        }
    }

    @MainActor func runEditingRegressionChecks() async throws -> [String: Bool] {
        var checks: [String: Bool] = [:]
        func editorState() async throws -> [String: Any] {
            let json = try await webView.evaluateJavaScript("JSON.stringify(window.moye.debugState())") as? String ?? "{}"
            return try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] ?? [:]
        }
        let imageFixture = "# 图片语义\n\n![示意图](missing.png \"说明\")\n\n![42](numeric.png)\n\n![](empty.png)\n\n保留正文。\n"
        load(imageFixture, url: nil, name: "图片回归.md")
        _ = try await webView.evaluateJavaScript("window.moye.files([{name:'测试.md',path:'/tmp/moye-test.md'}]); window.__moyeFileNode=document.querySelector('.file-item'); const heading=document.querySelector('.ProseMirror h1'); const range=document.createRange(); range.selectNodeContents(heading); range.collapse(false); const selection=window.getSelection(); selection.removeAllRanges(); selection.addRange(range); heading.closest('.ProseMirror').focus(); document.execCommand('insertText',false,'修改');")
        let edited = try await editorState()
        let editedMarkdown = edited["markdown"] as? String ?? ""
        checks["imageAltPreserved"] = editedMarkdown.contains("![示意图](missing.png \"说明\")") && editedMarkdown.contains("![42](numeric.png)") && editedMarkdown.contains("![](empty.png)") && editedMarkdown.contains("图片语义修改")
        checks["fileListStableDuringEdit"] = try await webView.evaluateJavaScript("window.__moyeFileNode===document.querySelector('.file-item')") as? Bool == true
        let richDepth = edited["richUndoDepth"] as? Int ?? 0
        _ = try await webView.evaluateJavaScript("window.moye.command('source'); window.moye.command('source'); true")
        let roundtrip = try await editorState()
        checks["richHistorySurvivesViewingSource"] = richDepth > 0 && roundtrip["richUndoDepth"] as? Int == richDepth && roundtrip["markdown"] as? String == editedMarkdown

        _ = try await webView.evaluateJavaScript("window.moye.command('source'); true")
        try await Task.sleep(nanoseconds: 100_000_000)
        let sourceBeforeEdit = try await editorState()
        checks["sourceSyncHasNoUndoEntry"] = sourceBeforeEdit["sourceUndoDepth"] as? Int == 0
        _ = try await webView.evaluateJavaScript("document.querySelector('#source-editor .cm-content').focus(); document.execCommand('selectAll'); document.execCommand('insertText',false,'# 源码导出回归\\n\\n源码编辑后导出不应改写正文历史。\\n')")
        let beforeExport = try await editorState()
        let exported = try await webView.evaluateJavaScript("window.moye.exportHTML()") as? String ?? ""
        let afterExport = try await editorState()
        checks["sourceExportDoesNotMutateRichState"] = exported.contains("源码导出回归") && beforeExport["richMarkdown"] as? String == afterExport["richMarkdown"] as? String && beforeExport["richUndoDepth"] as? Int == afterExport["richUndoDepth"] as? Int
        _ = try await webView.evaluateJavaScript("window.moye.command('source'); window.moye.command('source'); true")
        let sourceRoundtrip = try await editorState()
        checks["sourceHistorySurvivesViewingRich"] = (beforeExport["sourceUndoDepth"] as? Int ?? 0) > 0 && sourceRoundtrip["sourceUndoDepth"] as? Int == beforeExport["sourceUndoDepth"] as? Int
        checks["changedSourceResetsRichHistory"] = sourceRoundtrip["richUndoDepth"] as? Int == 0
        _ = try await webView.evaluateJavaScript("window.moye.command('source'); true")
        return checks
    }

    @MainActor func runDocumentSafetyChecks(in directory: URL) async throws -> [String: Bool] {
        var checks: [String: Bool] = [:]
        func editorState() async throws -> [String: Any] {
            let json = try await webView.evaluateJavaScript("JSON.stringify(window.moye.debugState())") as? String ?? "{}"
            return try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] ?? [:]
        }
        func activeDocument(at url: URL) async throws -> DocumentTab {
            try await waitForSmokeState {
                guard let tab = self.workspace.activeTab else { return false }
                return tab.isCurrentFile(url) && tab.canUseDocument
            }
            guard let tab = workspace.tabs.first(where: { $0.isCurrentFile(url) }), tab === workspace.activeTab else {
                throw LocalDocumentLink.Failure.invalid
            }
            return tab
        }
        func onlyOriginalTab() -> Bool {
            workspace.tabs.count == 1 && workspace.tabs.first === self && workspace.activeTab === self
        }
        let baseline = "# 已保存的基线\n\n关闭、重新打开与失败回退验证。\n"
        let url = directory.appendingPathComponent("safety-saved.md")
        try baseline.write(to: url, atomically: true, encoding: .utf8)
        load(baseline, url: url, name: url.lastPathComponent)
        _ = try await editorState()
        _ = try await webView.evaluateJavaScript("if (!window.moye.debugState().sourceMode) window.moye.command('source'); true")
        try await Task.sleep(nanoseconds: 100_000_000)
        _ = try await webView.evaluateJavaScript("document.querySelector('#source-editor .cm-content').focus(); document.execCommand('selectAll'); document.execCommand('insertText',false,'未保存并准备放弃的修改'); true")
        try await waitForSmokeState { self.dirty }
        checks["discardFixtureIsDirty"] = dirty
        let discardedGeneration = session.generation
        let edited = content
        let undoDepth = try await editorState()["sourceUndoDepth"] as? Int ?? 0
        func retainedEditingState() async throws -> Bool {
            let web = try await editorState()
            return smokeResponses.isEmpty && fileURL == url && dirty && content == edited && savedContent == baseline &&
                session.generation == discardedGeneration && web["markdown"] as? String == edited &&
                undoDepth > 0 && web["sourceUndoDepth"] as? Int == undoDepth
        }
        // 模拟已出现在侧栏、随后从磁盘移走的文件。错误面板只有一个确认按钮。
        let missing = directory.appendingPathComponent("missing-\(UUID().uuidString).md")
        allowedFilePaths = [missing.path]
        call("files", [[["name": "失效文件.md", "path": missing.path]]])
        smokeResponses = [.alertFirstButtonReturn]
        _ = try await webView.evaluateJavaScript("document.querySelector('.file-item').click(); true")
        try await waitForSmokeState { self.smokeResponses.isEmpty }
        checks["sidebarMissingFileKeepsEditsAndUndo"] = try await retainedEditingState()

        let target = directory.appendingPathComponent("switch-target.md")
        try Data([0xff, 0xfe, 0x80]).write(to: target)
        smokeResponses = [.alertFirstButtonReturn]
        workspace.application(NSApp, openFiles: [target.path])
        checks["finderInvalidUTF8KeepsEditsAndUndo"] = try await retainedEditingState()

        try Data(count: DocumentCapacity.warningBytes).write(to: target)
        smokeResponses = [.alertFirstButtonReturn]
        open(target)
        checks["cancelLargeOpenKeepsEditsAndUndo"] = try await retainedEditingState()

        checks["failedOpensKeepOriginalTab"] = onlyOriginalTab()
        try "另一篇笔记".write(to: target, atomically: true, encoding: .utf8)
        workspace.showFolder(directory)
        try await waitForSmokeState { self.allowedFilePaths.contains(target.path) }
        _ = try await webView.evaluateJavaScript("document.querySelector('.file-item[title$=\"/switch-target.md\"]').click(); true")
        let child = try await activeDocument(at: target)
        checks["newTabKeepsFilesSidebar"] = try await child.webView.evaluateJavaScript("!document.querySelector('#files-panel').hidden && document.querySelector('.file-item.active')?.title.endsWith('/switch-target.md')") as? Bool == true
        _ = try await child.webView.evaluateJavaScript("document.querySelector('[data-tab=outline]').click(); document.querySelector('#toggle-sidebar').click(); true")
        try await waitForSmokeState { self.workspace.sidebarPanel == "outline" && self.workspace.sidebarHidden }
        checks["sidebarChoiceReachesEarlierTab"] = try await webView.evaluateJavaScript("document.body.classList.contains('sidebar-hidden') && document.querySelector('[data-tab=outline]').getAttribute('aria-selected') === 'true'") as? Bool == true
        let replacementFolder = directory.appendingPathComponent("侧栏切换")
        try FileManager.default.createDirectory(at: replacementFolder, withIntermediateDirectories: true)
        workspace.showFolder(replacementFolder)
        checks["existingTabsShareNewFolder"] = try await webView.evaluateJavaScript("document.querySelector('#folder-label').textContent === '侧栏切换' && !document.querySelector('#files-panel').hidden && !document.body.classList.contains('sidebar-hidden') && !document.querySelector('.file-item')") as? Bool == true
        workspace.showFolder(directory)
        let sourceRetained = try await retainedEditingState()
        let diskBaseline = try String(contentsOf: url, encoding: .utf8)
        checks["openKeepsSourceEditsAndUndo"] = sourceRetained && diskBaseline == baseline && window.isDocumentEdited &&
            workspace.tabs.count == 2 && child !== self && child.window !== window && child.webView !== webView &&
            child.content == "另一篇笔记" && !child.dirty
        checks["documentsShareWindowTabGroup"] = window.tabGroup != nil && child.window.tabGroup === window.tabGroup

        _ = try await child.webView.evaluateJavaScript("""
            if (!window.moye.debugState().sourceMode) window.moye.command('source');
            document.querySelector('#source-editor .cm-content').focus();
            document.execCommand('selectAll');
            document.execCommand('insertText', false, '子标签未保存的修改');
            true
            """)
        try await waitForSmokeState { child.content == "子标签未保存的修改" && child.dirty }
        let childGeneration = child.session.generation
        let secondURL = directory.appendingPathComponent("finder-second.md")
        try "Finder 打开的笔记".write(to: secondURL, atomically: true, encoding: .utf8)
        workspace.application(NSApp, openFiles: [secondURL.path])
        let second = try await activeDocument(at: secondURL)
        checks["finderOpensAnotherDocument"] = workspace.tabs.count == 3 && second !== child && second !== self &&
            second.content == "Finder 打开的笔记" && !second.dirty && child.dirty && dirty
        workspace.application(NSApp, openFiles: [target.path])
        let selected = try await activeDocument(at: target)
        checks["finderSelectsExistingDirtyTab"] = workspace.tabs.count == 3 && selected === child &&
            child.session.generation == childGeneration && child.content == "子标签未保存的修改" && child.dirty

        let sessionDir = directory.appendingPathComponent("标签恢复", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(child.snapshot).write(to: sessionDir.appendingPathComponent("draft.json"))
        let migrated = try TabSession.read(from: sessionDir)
        checks["legacyDraftMigratesToTab"] = migrated?.drafts.count == 1 && migrated?.drafts.first?.content == child.content
        try workspace.snapshot().write(to: sessionDir)
        let recoveredTabs = try TabSession.read(from: sessionDir)
        checks["multipleTabDraftsRoundTrip"] = recoveredTabs?.drafts.count == 3 && recoveredTabs?.selected == 1 &&
            recoveredTabs?.drafts[0].content == edited && recoveredTabs?.drafts[0].savedContent == baseline &&
            recoveredTabs?.drafts[1].content == child.content && recoveredTabs?.drafts[1].savedContent == "另一篇笔记"
        smokeResponses = [.alertThirdButtonReturn]
        child.smokeResponses = [.alertSecondButtonReturn]
        let quit = workspace.applicationShouldTerminate(NSApp)
        checks["cancelQuitKeepsAllDirtyTabs"] = quit == .terminateCancel && dirty && content == edited && child.dirty

        child.smokeResponses = [.alertSecondButtonReturn]
        child.window.performClose(nil)
        try await waitForSmokeState { child.smokeResponses.isEmpty }
        checks["cancelCloseKeepsDirtyTab"] = workspace.activeTab === child && workspace.tabs.count == 3 &&
            workspace.tabs.contains { $0 === child } && child.dirty && child.content == "子标签未保存的修改"
        child.smokeResponses = [.alertThirdButtonReturn]
        child.window.performClose(nil)
        try await waitForSmokeState { !self.workspace.tabs.contains { $0 === child } }
        let childOnDisk = try String(contentsOf: target, encoding: .utf8)
        checks["discardCloseKeepsOtherTabs"] = child.smokeResponses.isEmpty && childOnDisk == "另一篇笔记" &&
            workspace.tabs.count == 2 && workspace.tabs.contains { $0 === second } && workspace.tabs.contains { $0 === self }
        workspace.select(second)
        _ = try await second.webView.evaluateJavaScript("document.querySelector('.ProseMirror').focus(); document.execCommand('selectAll'); document.execCommand('insertText',false,'只保存活动标签'); true")
        try await waitForSmokeState { second.dirty }
        let saveItem = NSApp.mainMenu?.items.flatMap { $0.submenu?.items ?? [] }.first { $0.action == #selector(saveDocument) }
        if let action = saveItem?.action { _ = NSApp.sendAction(action, to: saveItem?.target, from: saveItem) }
        let savedSecond = try String(contentsOf: secondURL, encoding: .utf8)
        checks["saveMenuTargetsSelectedTab"] = savedSecond == second.content && savedSecond.contains("只保存活动标签") && !second.dirty && dirty && content == edited
        second.window.performClose(nil)
        try await waitForSmokeState { onlyOriginalTab() }
        checks["closingChildrenPreservesSourceUndo"] = try await retainedEditingState()
        let reopened = workspace.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        checks["reopenSelectsRemainingDocument"] = reopened && onlyOriginalTab() && dirty && content == edited

        discardChanges()
        try await waitForSmokeState { self.canUseDocument }
        let restored = try await editorState()
        checks["discardSynchronizesEditors"] = !dirty && content == baseline && restored["markdown"] as? String == baseline && restored["richMarkdown"] as? String == baseline
        checks["discardResetsBothHistories"] = restored["sourceUndoDepth"] as? Int == 0 && restored["richUndoDepth"] as? Int == 0
        checks["discardRejectsOldChanges"] = !session.acceptsChange(discardedGeneration)
        _ = try await webView.evaluateJavaScript("window.moye.command('source'); document.querySelector('.ProseMirror').focus(); document.execCommand('undo'); true")
        let afterUndo = try await editorState()
        checks["discardCannotBeUndone"] = afterUndo["markdown"] as? String == baseline

        content = baseline + "\n准备保存的修改"
        try "外部修改".write(to: url, atomically: true, encoding: .utf8)
        smokeResponses = [.alertFirstButtonReturn]
        let canceledModified = !save()
        let external = try String(contentsOf: url, encoding: .utf8)
        checks["modifiedFileCancelPreservesDisk"] = canceledModified && external == "外部修改" && dirty

        let invalid = Data([0xff, 0xfe, 0x80])
        try invalid.write(to: url)
        smokeResponses = [.alertFirstButtonReturn]
        let canceledUnreadable = !save()
        let protectedBytes = try Data(contentsOf: url)
        checks["unreadableFileCancelPreservesBytes"] = canceledUnreadable && protectedBytes == invalid && dirty
        smokeResponses = [.alertSecondButtonReturn]
        let overwritten = save()
        let overwrittenText = try String(contentsOf: url, encoding: .utf8)
        checks["unreadableFileExplicitOverwrite"] = overwritten && overwrittenText == content && !dirty

        try FileManager.default.removeItem(at: url)
        content += "\n文件已删除"
        smokeResponses = [.alertFirstButtonReturn]
        checks["missingFileCancelDoesNotRecreate"] = !save() && !FileManager.default.fileExists(atPath: url.path) && dirty
        smokeResponses = [.alertSecondButtonReturn]
        let recreated = save()
        let recreatedText = try String(contentsOf: url, encoding: .utf8)
        checks["missingFileExplicitRecreate"] = recreated && recreatedText == content && !dirty
        // 草稿载入完成后，失效的 Finder 请求也不能阻塞队列中的下一份文档。
        let recoveredEdit = content + "\n恢复的编辑"
        workspace.pendingURLs = [missing, target]
        smokeResponses = [.alertFirstButtonReturn]
        load(recoveredEdit, url: url, name: url.lastPathComponent, recovered: true)
        let queued = try await activeDocument(at: target)
        let sourceOnDisk = try String(contentsOf: url, encoding: .utf8)
        checks["pendingOpenFailureKeepsDraft"] = smokeResponses.isEmpty && isCurrentFile(url) && dirty &&
            content == recoveredEdit && savedContent == recreatedText && sourceOnDisk == recreatedText
        checks["loadDrainsPendingURLs"] = workspace.pendingURLs.isEmpty && workspace.tabs.count == 2 &&
            queued.content == "另一篇笔记" && !queued.dirty
        let recoveredGeneration = session.generation
        queued.open(url)
        let selectedSource = try await activeDocument(at: url)
        checks["sameFileOpenSelectsRecoveredDraft"] = workspace.tabs.count == 2 && selectedSource === self &&
            session.generation == recoveredGeneration && dirty && content == recoveredEdit
        open(target)
        let selectedQueued = try await activeDocument(at: target)
        checks["openReusesQueuedTab"] = selectedQueued === queued && workspace.tabs.count == 2
        queued.window.performClose(nil)
        try await waitForSmokeState { onlyOriginalTab() }
        checks["safetyAlertsConsumed"] = smokeResponses.isEmpty && queued.smokeResponses.isEmpty && second.smokeResponses.isEmpty
        return checks
    }

    @MainActor func runExternalReloadChecks(in directory: URL) async throws -> [String: Bool] {
        var checks: [String: Bool] = [:]
        let url = directory.appendingPathComponent("外部刷新.md")
        let original = (1...60).map { "## 章节\($0)\n\n段落\($0)\n" }.joined(separator: "\n")
        let changed = "## 外部新增\n\n" + original
        let active = Notification(name: NSApplication.didBecomeActiveNotification)
        try original.write(to: url, atomically: true, encoding: .utf8)
        load(original, url: url, name: url.lastPathComponent)
        try await waitForSmokeState { self.canUseDocument }
        _ = try await webView.evaluateJavaScript("if (window.moye.debugState().sourceMode) window.moye.command('source'); true")
        try await Task.sleep(nanoseconds: 80_000_000)
        let heading = "Array.from(document.querySelectorAll('.ProseMirror h2')).find(el => el.textContent === '章节30')"
        let before = try await webView.evaluateJavaScript("\(heading).scrollIntoView({block:'start',behavior:'instant'}); \(heading).getBoundingClientRect().top") as? Double
        let generation = session.generation
        try changed.write(to: url, atomically: true, encoding: .utf8)
        workspace.application(NSApp, openFiles: [url.path, url.path])
        workspace.applicationDidBecomeActive(active)
        try await waitForSmokeState { self.canUseDocument && self.content == changed }
        let after = try await webView.evaluateJavaScript("\(heading).getBoundingClientRect().top") as? Double
        checks["reopenRefreshesCleanTabOnce"] = workspace.activeTab === self && !dirty && savedContent == changed && session.generation == generation + 1
        checks["reloadKeepsVisibleParagraph"] = before != nil && after != nil && abs((before ?? 0) - (after ?? 0)) < 3

        command("source")
        try await Task.sleep(nanoseconds: 100_000_000)
        let sourceLine = "Array.from(document.querySelectorAll('#source-editor .cm-line')).find(el => el.textContent === '## 章节30')"
        let sourceBefore = try await webView.evaluateJavaScript("\(sourceLine)?.getBoundingClientRect().top") as? Double
        let latest = "新增的首段\n\n" + changed + "\n回到应用后读取的末段"
        try latest.write(to: url, atomically: true, encoding: .utf8)
        workspace.applicationDidBecomeActive(active)
        try await waitForSmokeState { self.canUseDocument && self.savedContent == latest }
        checks["activationRefreshesBothEditors"] = try await webView.evaluateJavaScript("window.moye.debugState().richMarkdown.endsWith('回到应用后读取的末段') && window.moye.debugState().markdown.endsWith('回到应用后读取的末段')") as? Bool == true

        try await Task.sleep(nanoseconds: 80_000_000)
        let sourceAfter = try await webView.evaluateJavaScript("\(sourceLine)?.getBoundingClientRect().top") as? Double
        checks["reloadKeepsVisibleSourceLine"] = sourceBefore != nil && sourceAfter != nil && abs((sourceBefore ?? 0) - (sourceAfter ?? 0)) < 3
        _ = try await webView.evaluateJavaScript("document.querySelector('#source-editor .cm-content').focus(); document.execCommand('insertText',false,'本地键入'); true")
        try await waitForSmokeState { self.dirty }
        let baselineJSON = String(decoding: try JSONEncoder().encode(latest), as: UTF8.self)
        let refused = try await webView.evaluateJavaScript("window.moye.reload('磁盘替换', \(baselineJSON), \(session.generation))") as? Bool
        checks["reloadRejectsUnreportedEditorEdits"] = refused == false && content.contains("本地键入") && savedContent == latest

        let draft = latest + "\n本地草稿"
        try "磁盘上的另一版".write(to: url, atomically: true, encoding: .utf8)
        load(draft, url: url, name: url.lastPathComponent, recovered: true)
        workspace.applicationDidBecomeActive(active)
        workspace.application(NSApp, openFiles: [url.path])
        let restoredGeneration = session.generation
        try await waitForSmokeState { self.canUseDocument && self.diskNotice != nil && self.workspace.pendingURLs.isEmpty }
        let notice = try await webView.evaluateJavaScript("document.getElementById('save-status').textContent") as? String
        checks["recoveryDefersCheckAndProtectsDraft"] = session.generation == restoredGeneration && dirty && content == draft && snapshot?.savedContent == latest && notice?.contains("保留本地草稿") == true
        smokeResponses = [.alertFirstButtonReturn]
        let canceled = !save()
        let disk = try String(contentsOf: url, encoding: .utf8)
        checks["externalEditStillConflictsOnSave"] = canceled && disk == "磁盘上的另一版" && smokeResponses.isEmpty
        command("source")
        return checks
    }

    @MainActor func runFinderMenuChecks(in directory: URL) async throws -> [String: Bool] {
        let file = directory.appendingPathComponent("Finder 定位.md")
        try "# 用于 Finder 定位验证\n".write(to: file, atomically: true, encoding: .utf8)
        let previousFile = fileURL
        let previousContent = content
        allowedFilePaths = [file.path]
        defer { workspace.refreshFiles() }
        let entries = [["name": file.lastPathComponent, "path": file.path]]
        call("files", [entries])
        let suppressedDefault = try await webView.evaluateJavaScript("""
            (() => {
              document.querySelector('[data-tab="files"]').click();
              const row = document.querySelector('.file-item');
              const rect = row.getBoundingClientRect();
              return !row.dispatchEvent(new MouseEvent('contextmenu', {
                bubbles: true, cancelable: true, button: 2,
                clientX: rect.left + rect.width / 2, clientY: rect.top + rect.height / 2
              }));
            })()
            """) as? Bool == true
        try await Task.sleep(nanoseconds: 100_000_000)
        let menuItem = smokeFileContextMenu?.item(at: 0)
        if let item = menuItem, let action = item.action {
            _ = NSApp.sendAction(action, to: item.target, from: item)
        }
        let revealed = smokeRevealedFile == file
        let documentUnchanged = fileURL == previousFile && content == previousContent
        smokeFileContextMenu = nil
        showFileContextMenu(["path": directory.appendingPathComponent("未列出.md").path, "x": CGFloat(20), "y": CGFloat(100)])
        let blocksUnlisted = smokeFileContextMenu == nil
        _ = try await webView.evaluateJavaScript("document.querySelector('[data-tab=outline]').click(); true")
        return ["fileMenuSuppressesDefault": suppressedDefault,
                "fileMenuIncludesReveal": menuItem?.title == "在 Finder 中显示",
                "fileMenuRevealsSelectedFile": revealed,
                "fileMenuKeepsDocument": documentUnchanged,
                "fileMenuRejectsUnlistedPath": blocksUnlisted]
    }

    @MainActor func waitForSmokeState(line: Int = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw NSError(domain: "MoYeSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: "等待编辑器状态同步超时（main.swift 第 \(line) 行）。"])
    }

    @MainActor func runLocalLinkChecks(in directory: URL) async throws -> [String: Bool] {
        let source = directory.appendingPathComponent("链接测试.md")
        let target = directory.appendingPathComponent("另一篇.md")
        let pdf = directory.appendingPathComponent("设计 稿.pdf")
        let fixture = "# 链接测试\n\n[笔记](./另一篇.md)\n\n[设计](./设计%20稿.pdf)\n\n[失效](./missing-link.md)\n"
        try fixture.write(to: source, atomically: true, encoding: .utf8)
        try "目标正文".write(to: target, atomically: true, encoding: .utf8)
        try Data().write(to: pdf)
        load(fixture, url: source, name: source.lastPathComponent)
        _ = try await webView.evaluateJavaScript("if(window.moye.debugState().sourceMode) window.moye.command('source'); true")
        func click(_ index: Int, command: Bool) async throws {
            let coords = try await webView.evaluateJavaScript("""
                (() => { const a = document.querySelectorAll('.ProseMirror a')[\(index)]; a.scrollIntoView({block:'center'});
                  window.__linkMouseDown = false;
                  a.addEventListener('mousedown', () => { window.__linkMouseDown = true }, {once:true});
                  const r = a.getBoundingClientRect(); return [r.x+r.width/2, r.y+r.height/2]; })()
                """) as? [CGFloat]
            guard let coords = coords, coords.count == 2 else { throw LocalDocumentLink.Failure.invalid }
            let point = webView.convert(NSPoint(x: coords[0], y: webView.isFlipped ? coords[1] : webView.bounds.height - coords[1]), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: command ? .command : [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                    window.sendEvent(event)
                    if type == .leftMouseDown {
                        // 等 WebKit 收到按下事件再释放，避免切回原生标签时鼠标事件乱序。
                        for _ in 0..<50 {
                            if try await webView.evaluateJavaScript("window.__linkMouseDown") as? Bool == true { break }
                            try await Task.sleep(nanoseconds: 10_000_000)
                        }
                    }
                }
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        try await waitForSmokeState { self.canUseDocument }
        var checks: [String: Bool] = [:]
        try await click(0, command: false)
        _ = try await webView.evaluateJavaScript("document.execCommand('insertText',false,'编辑'); true")
        try await waitForSmokeState { self.dirty && self.content.contains("编辑") }
        let edited = content
        let generation = session.generation
        let undoDepth = try await webView.evaluateJavaScript("window.moye.debugState().richUndoDepth") as? Int ?? 0
        func sourceRetained() async throws -> Bool {
            let currentDepth = try await webView.evaluateJavaScript("window.moye.debugState().richUndoDepth") as? Int
            return isCurrentFile(source) && dirty && content == edited && savedContent == fixture &&
                session.generation == generation && undoDepth > 0 && currentDepth == undoDepth
        }
        checks["ordinaryLinkClickEditsText"] = workspace.tabs.count == 1 && workspace.activeTab === self &&
            isCurrentFile(source) && dirty && edited.contains("编辑")
        try await click(1, command: true)
        try await waitForSmokeState { self.smokeLinkedPDF != nil }
        checks["commandClickRoutesPDF"] = smokeLinkedPDF == pdf.resolvingSymlinksInPath() && fileURL == source && content == edited
        _ = try await webView.evaluateJavaScript("document.querySelector('#read-mode').click(); true")
        smokeLinkedPDF = nil
        try await click(1, command: false)
        try await waitForSmokeState { self.smokeLinkedPDF != nil }
        checks["readModePlainClickPDF"] = smokeLinkedPDF == pdf.resolvingSymlinksInPath() && content == edited
        _ = try await webView.evaluateJavaScript("document.querySelector('#edit-mode').click(); true")
        smokeResponses = [.alertFirstButtonReturn]
        try await click(2, command: true)
        try await waitForSmokeState { self.smokeResponses.isEmpty }
        let retainedAfterMissing = try await sourceRetained()
        checks["missingLinkKeepsEdits"] = retainedAfterMissing && workspace.tabs.count == 1 && workspace.activeTab === self
        try Data([0xff, 0xfe, 0x80]).write(to: target)
        smokeResponses = [.alertFirstButtonReturn]
        try await click(0, command: true)
        try await waitForSmokeState { self.smokeResponses.isEmpty }
        let retainedAfterInvalid = try await sourceRetained()
        checks["invalidLinkedMarkdownKeepsEdits"] = retainedAfterInvalid && workspace.tabs.count == 1 && workspace.activeTab === self
        try "目标正文".write(to: target, atomically: true, encoding: .utf8)
        try await click(0, command: true)
        try await waitForSmokeState {
            guard let tab = self.workspace.activeTab else { return false }
            return tab.isCurrentFile(target) && tab.canUseDocument
        }
        guard let linked = workspace.tabs.first(where: { $0.isCurrentFile(target) }) else { throw LocalDocumentLink.Failure.invalid }
        let linkedMarkdown = try await linked.webView.evaluateJavaScript("window.moye.debugState().markdown") as? String
        let sourceOnDisk = try String(contentsOf: source, encoding: .utf8)
        let retainedAfterOpen = try await sourceRetained()
        checks["commandClickOpensMarkdownInNewTab"] = workspace.tabs.count == 2 && workspace.activeTab === linked &&
            linked !== self && linked.window !== window && linked.webView !== webView && !linked.dirty &&
            linked.content == "目标正文" && linkedMarkdown == linked.content && sourceOnDisk == fixture && retainedAfterOpen

        linked.open(source)
        try await waitForSmokeState { self.workspace.activeTab === self }
        let linkedGeneration = linked.session.generation
        try await click(0, command: true)
        try await waitForSmokeState { self.workspace.activeTab === linked && linked.canUseDocument }
        checks["repeatCommandClickSelectsExistingTab"] = workspace.tabs.count == 2 && linked.session.generation == linkedGeneration
        linked.window.performClose(nil)
        try await waitForSmokeState { self.workspace.tabs.count == 1 && self.workspace.activeTab === self }
        checks["closingLinkedTabKeepsSourceEditsAndUndo"] = try await sourceRetained()
        return checks
    }

    func finishSmokeTest(_ result: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            let path = ProcessInfo.processInfo.environment["MOYE_SMOKE_RESULT"] ?? "/tmp/moye-smoke-result.json"
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
            print(String(data: data, encoding: .utf8) ?? "")
        }
        exit(result["passed"] as? Bool == true ? 0 : 1)
    }
}

let app = NSApplication.shared
let delegate = DocumentWorkspace()
app.delegate = delegate
app.run()
