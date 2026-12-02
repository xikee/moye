import AppKit
import WebKit
import ImageIO
import UniformTypeIdentifiers

// 导出器只从源文档目录读取真实的图片，不通过网络获取或向页面回传文件内容。
enum PortableHTML {
    static func render(parts: [String], sources: [String], directory: URL?) throws -> String {
        guard parts.count == sources.count + 1 else { throw CocoaError(.fileWriteUnknown) }
        var result = parts[0], cache = [String: String]()
        for (index, source) in sources.enumerated() {
            if cache[source] == nil { cache[source] = imageAttribute(source, directory: directory) }
            result += cache[source]! + parts[index + 1]
        }
        return result
    }

    private static func imageAttribute(_ source: String, directory: URL?) -> String {
        let reference = source.prefix { $0 != "?" && $0 != "#" }
        guard let base = directory?.resolvingSymlinksInPath().standardizedFileURL, base.isFileURL, base.path != "/",
              let path = reference.removingPercentEncoding, !path.isEmpty,
              !path.hasPrefix("/"), !path.contains("\\"),
              path.rangeOfCharacter(from: .controlCharacters) == nil,
              path.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression) == nil else { return "" }
        var url = base
        for component in path.split(separator: "/") where component != "." {
            url = component == ".." ? url.deletingLastPathComponent() : url.appendingPathComponent(String(component)).resolvingSymlinksInPath()
            guard url.standardizedFileURL.pathComponents.starts(with: base.pathComponents) else { return "" }
        }
        guard let fileType = UTType(filenameExtension: url.pathExtension), fileType.conforms(to: .image),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let data = try? Data(contentsOf: url) else { return "" }
        let mime: String
        if fileType == .svg {
            // ImageIO 在部分系统上不识别 SVG；仅校验根元素，不解析任何外部实体。
            guard let xml = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
                  let root = xml.rootElement(), root.localName == "svg", root.uri == "http://www.w3.org/2000/svg" else { return "" }
            mime = "image/svg+xml"
        } else {
            guard let image = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(image) > 0,
                  let identifier = CGImageSourceGetType(image), let type = UTType(identifier as String),
                  type.conforms(to: .image), let detected = type.preferredMIMEType else { return "" }
            mime = detected
        }
        let anchor = source.firstIndex(of: "#").flatMap { source[source.index(after: $0)...].removingPercentEncoding }?
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        return " src=\"data:\(mime);base64,\(data.base64EncodedString())\(anchor.map { "#" + $0 } ?? "")\""
    }
}

// PDF 使用独立的静态排版视图，避免应用的滚动容器影响分页。
final class PDFExporter: NSObject, WKNavigationDelegate {
    private var view: WKWebView!
    private var continuation: CheckedContinuation<Void, Error>?
    private let resources: ResourceHandler

    init(resources: ResourceHandler) { self.resources = resources }

    @MainActor func render(html: String, to destination: URL) async throws {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(resources, forURLScheme: "moye")
        let width: CGFloat = 499.28
        let pageHeight: CGFloat = 753.89
        view = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: 800), configuration: configuration)
        view.navigationDelegate = self
        let style = "<style>body{width:auto;max-width:none;margin:0;padding:0;font-size:11px;line-height:1.9}h1{font-size:23px}h2{font-size:16px}h3{font-size:13px}pre{white-space:pre-wrap;overflow-wrap:anywhere}img{max-height:680px;object-fit:contain}*{box-sizing:border-box}</style>"
        let document = html.replacingOccurrences(of: "</head>", with: style + "</head>")
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.continuation = continuation
            view.loadHTMLString(document, baseURL: URL(string: "moye://document/"))
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self = self, let continuation = self.continuation else { return }
                self.continuation = nil
                self.view.stopLoading()
                continuation.resume(throwing: NSError(domain: "MoYe.PDF", code: 4, userInfo: [NSLocalizedDescriptionKey: "图片或文档载入超时，请检查网络后重试。 "]))
            }
        }
        let metricsScript = """
        (() => {
          const height = Math.max(1, Math.ceil(document.body.getBoundingClientRect().bottom + 10));
          const blocks = [...document.querySelectorAll('p,h1,h2,h3,h4,pre,blockquote,tr,img,math[display="block"]')].map(el => {
            const rect = el.getBoundingClientRect(); return {top:rect.top,bottom:rect.bottom,height:rect.height};
          });
          const lines = [];
          const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
          while (walker.nextNode()) {
            const node = walker.currentNode;
            if (!node.textContent.trim()) continue;
            const range = document.createRange(); range.selectNodeContents(node);
            for (const rect of range.getClientRects()) if (rect.height) lines.push({top:rect.top,bottom:rect.bottom});
          }
          const cuts = [0];
          while (cuts[cuts.length-1] + \(pageHeight) < height) {
            const start = cuts[cuts.length-1];
            let end = start + \(pageHeight);
            const block = blocks.find(b => b.top < end && b.bottom > end && b.height < \(pageHeight * 0.65) && b.top > start + \(pageHeight * 0.55));
            if (block) end = block.top - 3;
            for (let attempt=0; attempt<10; attempt++) {
              const crossing = lines.filter(line => line.top < end && line.bottom > end);
              if (!crossing.length) break;
              end = Math.min(...crossing.map(line => line.top)) - 1;
            }
            cuts.push(Math.max(start + 20, end));
            if (cuts.length > 500) throw new Error('文档超过 500 页');
          }
          cuts.push(height);
          return {height,cuts};
        })()
        """
        guard let metrics = try await view.evaluateJavaScript(metricsScript) as? [String: Any],
              let height = metrics["height"] as? Double,
              let cuts = metrics["cuts"] as? [Double], height > 0, height < 400_000 else {
            throw NSError(domain: "MoYe.PDF", code: 1, userInfo: [NSLocalizedDescriptionKey: "文档排版尺寸无效。"])
        }
        let pdfConfiguration = WKPDFConfiguration()
        pdfConfiguration.rect = CGRect(x: 0, y: 0, width: width, height: height)
        let data = try await view.pdf(configuration: pdfConfiguration)
        guard let provider = CGDataProvider(data: data as CFData), let pdf = CGPDFDocument(provider), let sourcePage = pdf.page(at: 1) else {
            throw NSError(domain: "MoYe.PDF", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法生成 PDF 页面。"])
        }
        let output = NSMutableData()
        var paper = CGRect(x: 0, y: 0, width: 595.28, height: 841.89)
        guard let consumer = CGDataConsumer(data: output), let context = CGContext(consumer: consumer, mediaBox: &paper, nil) else {
            throw NSError(domain: "MoYe.PDF", code: 3, userInfo: [NSLocalizedDescriptionKey: "无法创建 PDF 文件。"])
        }
        for index in 0..<(cuts.count - 1) {
            context.beginPDFPage(nil)
            context.saveGState()
            let sliceHeight = min(pageHeight, cuts[index + 1] - cuts[index])
            context.clip(to: CGRect(x: 48, y: paper.height - 44 - sliceHeight, width: width, height: sliceHeight))
            context.translateBy(x: 48, y: paper.height - 44 - height + cuts[index])
            context.drawPDFPage(sourcePage)
            context.restoreGState()
            context.endPDFPage()
        }
        context.closePDF()
        try (output as Data).write(to: destination, options: .atomic)
        view.navigationDelegate = nil
        view = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { continuation?.resume(); continuation = nil }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { continuation?.resume(throwing: error); continuation = nil }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { continuation?.resume(throwing: error); continuation = nil }
}
