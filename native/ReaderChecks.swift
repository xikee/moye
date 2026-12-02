import AppKit
import WebKit
import PDFKit

extension DocumentTab {
    // 无人值守运行时，WebKit 可能暂停隐藏窗口的显示刷新。仅为测试页驱动这些帧。
    func configureSmokeFrames(_ configuration: WKWebViewConfiguration) {
        configuration.userContentController.addUserScript(WKUserScript(source: """
            (() => {
              const request = window.requestAnimationFrame.bind(window);
              const cancel = window.cancelAnimationFrame.bind(window);
              const pending = new Map();
              let next = -1;
              window.requestAnimationFrame = callback => {
                if (!document.hidden) return request(callback);
                const id = next--; pending.set(id, callback); return id;
              };
              window.cancelAnimationFrame = id => id < 0 ? pending.delete(id) : cancel(id);
              window.__moyeSmokeFrame = () => {
                const now = performance.now();
                for (const id of [...pending.keys()]) {
                  const callback = pending.get(id);
                  if (callback) { pending.delete(id); callback(now); }
                }
              };
            })();
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }

    @MainActor func runReaderChecks(project: URL, output: URL) async throws -> [String: Bool] {
        var checks: [String: Bool] = [:]
        workspace.select(self)
        NSApp.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        let visibility = try await webView.evaluateJavaScript("document.visibilityState") as? String
        print("Reader QA window: \(visibility ?? "unknown"), visible=\(window.isVisible), occlusion=\(window.occlusionState.rawValue)"); fflush(stdout)
        let tests = project.appendingPathComponent("tests")
        func runScript(_ name: String, arguments: [String: Any] = [:]) async throws {
            print("Reader QA: \(name)"); fflush(stdout)
            let script = try String(contentsOf: tests.appendingPathComponent(name), encoding: .utf8)
            let value: Any?
            do {
                value = try await webView.callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: .page)
            } catch let error as NSError {
                let detail = error.userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
                throw NSError(domain: "ReaderQA", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(name): \(detail)"])
            }
            guard let results = value as? [String: Bool], !results.isEmpty else { throw CocoaError(.coderValueNotFound) }
            checks.merge(results) { _, latest in latest }
        }
        let fm = FileManager.default
        let fixtureDirectory = project.appendingPathComponent("docs/reader-qa-2026-12-02")
        let sample = output.appendingPathComponent("阅读复测.md")
        try fm.copyItem(at: fixtureDirectory.appendingPathComponent(sample.lastPathComponent), to: sample)
        try fm.copyItem(at: fixtureDirectory.appendingPathComponent("figure.png"), to: output.appendingPathComponent("figure.png"))
        let original = try String(contentsOf: sample, encoding: .utf8)
        load(original, url: sample, name: sample.lastPathComponent)
        try await waitForSmokeState { self.canUseDocument }
        if try await webView.evaluateJavaScript("window.moye.debugState().sourceMode") as? Bool == true {
            _ = try await webView.evaluateJavaScript("window.moye.command('source'); true")
        }
        let exports = output.appendingPathComponent("离线导出")
        try fm.createDirectory(at: exports, withIntermediateDirectories: true)
        for suffix in ["html", "pdf"] {
            let url = exports.appendingPathComponent("阅读复测." + suffix)
            smokeExportURL = url
            let collapsed = try await webView.evaluateJavaScript("""
                (() => { document.querySelector('#more-button').click();
                  document.querySelector('[data-action=export\(suffix.uppercased())]').click();
                  return document.querySelector('#more-menu').hidden && document.querySelector('#more-button').getAttribute('aria-expanded') === 'false'; })()
                """) as? Bool == true
            try await waitForSmokeState { fm.fileExists(atPath: url.path) }
            checks["exportMenuCollapsed_" + suffix] = collapsed
        }
        smokeExportURL = nil
        let pdf = PDFDocument(url: exports.appendingPathComponent("阅读复测.pdf"))
        checks["samplePDFReopened"] = pdf?.findString("=", withOptions: []).count == 1 && pdf?.string?.contains("√") == true && pdf?.string?.contains("\\frac") == false
        let reader = WKWebView(frame: NSRect(x: 0, y: 0, width: 700, height: 800))
        reader.loadFileURL(exports.appendingPathComponent("阅读复测.html"), allowingReadAccessTo: exports)
        for _ in 0..<80 {
            if (try? await reader.evaluateJavaScript("document.images[0]?.naturalWidth === 128 && document.querySelectorAll('math').length === 2 && !!document.querySelector('msup') && !!document.querySelector('mfrac') && !!document.querySelector('msqrt')") as? Bool) == true {
                checks["sampleHTMLReopened"] = true
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        checks["sampleHTMLReopened"] = checks["sampleHTMLReopened"] ?? false
        try await runScript("reader-controls-smoke.js")
        try await waitForSmokeState { self.dirty }
        let saved = save()
        let changed = try String(contentsOf: sample, encoding: .utf8)
        let yaml = String(original.prefix { $0 != "#" }).trimmingCharacters(in: .newlines)
        checks["qaSampleDiskSave"] = saved && changed.hasPrefix(yaml + "\n") && changed.contains("只改这里。青竹") && changed.contains("[reserve]: ./公式导出实测.pdf")
        let many = output.appendingPathComponent("501 篇笔记")
        try fm.createDirectory(at: many, withIntermediateDirectories: true)
        for i in 1...501 { try Data().write(to: many.appendingPathComponent(String(format: "笔记-%04d.md", i))) }
        workspace.showFolder(many)
        try await waitForSmokeState { self.allowedFilePaths.count == 501 }
        checks["all501FilesReachable"] = try await webView.evaluateJavaScript("""
            (() => { const more = document.querySelector('#more-files');
              const paged = !more.hidden && more.textContent.includes('500 / 501') && document.querySelectorAll('.file-item').length === 500;
              more.click(); return paged && more.hidden && document.querySelectorAll('.file-item').length === 501 && !!document.querySelector('.file-item[title$="/笔记-0501.md"]'); })()
            """) as? Bool == true
        workspace.setSidebar(panel: "outline", hidden: false)
        let longDocument = try String(contentsOf: fixtureDirectory.appendingPathComponent("80节长文.md"), encoding: .utf8)
        try await runScript("navigation-smoke.js", arguments: ["longDocument": longDocument])
        try await runScript("markdown-fidelity-smoke.js")
        try await runScript("reading-mode.smoke.js")
        let typesettingSample = String(repeating: longDocument + "\n", count: 1 + 128 * 1024 / longDocument.utf8.count)
        load(typesettingSample, url: nil, name: "长文排版.md")
        let loading = window.subtitle == "正在排版文档…"
        try await waitForSmokeState { self.canUseDocument }
        checks["typesettingFeedback"] = loading && window.subtitle.isEmpty
        return checks
    }
}
