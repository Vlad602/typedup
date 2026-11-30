// Checks the built site in the system's WebKit — the engine inside Safari on this Mac — at the
// widths of phones, tablets and Macs, in light and dark:
//
//   python3 Scripts/build-site.py && swift Scripts/site-check.swift dist/www [--shots DIR]
//
// For every page and width: the page does not scroll sideways (2026-11-12 it did, by up to 25 px at
// 600–1100 px: a glow behind a picture reached past the page's margin); every picture loads; a
// <picture> shows its dark variant in dark and its light one in light; no heading, paragraph, button
// or list item ends on a line holding a single word; what is only for phones
// (.phone-only — this Mac has a mouse) is not shown, and what is only for a Mac (.computer-only, the
// Download buttons) is. --shots: also a picture of the top of every page at every width.
//
// Off the screen and without a Dock icon: nothing appears, nothing is brought to the front. The
// pages are served to WebKit from the folder by this program itself, at addresses like a host's
// (site://local/privacy/) — 404.html links from the site's top, which a file:// address cannot
// show. No server, no network, nothing kept. Each page gets a window of its own, and the check
// confirms the page was laid out at the width asked for. Exit 1 on any problem.
import AppKit
import WebKit

let args = Array(CommandLine.arguments.dropFirst())
guard let folderArg = args.first, FileManager.default.fileExists(atPath: folderArg) else {
    print("usage: swift Scripts/site-check.swift dist/www [--shots DIR]"); exit(2)
}
let root = URL(fileURLWithPath: folderArg, isDirectory: true).standardizedFileURL
let shots: URL? = args.firstIndex(of: "--shots").flatMap { $0 + 1 < args.count ? URL(fileURLWithPath: args[$0 + 1], isDirectory: true) : nil }
if let shots { try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true) }

let pages: [URL] = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
    .filter { $0.pathExtension == "html" }.map(\.standardizedFileURL).sorted { $0.path < $1.path }
// The page with pictures and a two-column first screen at every width; the texts at a few.
let allWidths: [CGFloat] = [320, 360, 390, 430, 600, 700, 800, 860, 861, 900, 1024, 1100, 1280, 1440]
let someWidths: [CGFloat] = [320, 390, 800, 1024, 1440]
struct Check { let page: URL; let width: CGFloat; let dark: Bool }
var checks: [Check] = []
for page in pages {
    let isHome = page.deletingLastPathComponent() == root && page.lastPathComponent == "index.html"
    for width in isHome ? allWidths : someWidths {
        checks.append(Check(page: page, width: width, dark: false))
        if isHome || width == 390 { checks.append(Check(page: page, width: width, dark: true)) }
    }
}

/// A page's address: folders for `…/index.html`, as the site links to them.
func address(_ page: URL) -> URL {
    var path = String(page.path.dropFirst(root.path.count))
    if path.hasSuffix("/index.html") { path.removeLast("index.html".count) }
    return URL(string: "site://local\(path)")!
}

/// Serves the folder to WebKit, as a host would: a folder's address gives its index.html.
final class Files: NSObject, WKURLSchemeHandler {
    static let types = ["html": "text/html", "css": "text/css", "png": "image/png", "jpg": "image/jpeg",
                        "svg": "image/svg+xml", "txt": "text/plain", "xml": "application/xml", "json": "application/json"]
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        var file = root.appendingPathComponent(url.path)
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: file.path, isDirectory: &isFolder), isFolder.boolValue {
            file = file.appendingPathComponent("index.html")
        }
        guard let data = try? Data(contentsOf: file) else {
            task.didReceive(HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: [:])!)
            task.didFinish()
            return
        }
        let type = Self.types[file.pathExtension.lowercased()] ?? "application/octet-stream"
        task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                        headerFields: ["Content-Type": type, "Content-Length": "\(data.count)"])!)
        task.didReceive(data)
        task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

final class Checker: NSObject, WKNavigationDelegate {
    var queue: [Check]
    var problems: [String] = []
    var done = 0
    let files = Files()
    var web: WKWebView?
    var window: NSWindow?
    var current: Check?

    init(_ checks: [Check]) { queue = checks }

    func next() {
        window?.close()
        guard let check = queue.first else { finish(); return }
        queue.removeFirst()
        current = check
        let frame = NSRect(x: 0, y: 0, width: check.width, height: 800)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(files, forURLScheme: "site")
        let web = WKWebView(frame: frame, configuration: config)
        web.navigationDelegate = self
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: check.dark ? .darkAqua : .aqua)
        web.appearance = window.appearance
        window.contentView = web
        window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        window.orderFrontRegardless()
        self.web = web
        self.window = window
        web.load(URLRequest(url: address(check.page)))
    }

    func name(_ check: Check) -> String {
        "\(check.page.path.replacingOccurrences(of: root.path + "/", with: "")) at \(Int(check.width)) px, \(check.dark ? "dark" : "light")"
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let check = current else { return }
        // Lazy pictures load now, not when scrolled to; fonts and pictures settle.
        webView.evaluateJavaScript("document.querySelectorAll('img[loading=lazy]').forEach(i => i.loading = 'eager'); 0") { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { self.inspect(check) }
        }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail(error) }
    func fail(_ error: Error) {
        if let check = current { problems.append("\(name(check)): did not load — \(error.localizedDescription)") }
        next()
    }

    func inspect(_ check: Check) {
        guard let web else { return }
        let js = """
        document.querySelectorAll('details').forEach(d => d.open = true);
        const orphans = [];
        for (const el of document.querySelectorAll('h1, h2, h3, p, summary, figcaption, td, th, .button, .also b, .also span, ol li')) {
          if (el.closest('.sheet') || el.getClientRects().length === 0) continue;
          const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
          const lines = [];
          let last = '';
          for (let node; (node = walker.nextNode()); ) {
            for (const m of node.nodeValue.matchAll(/[^ \\t\\n\\r]+/g)) {
              const range = document.createRange();
              range.setStart(node, m.index); range.setEnd(node, m.index + m[0].length);
              const rect = range.getClientRects()[0];
              if (!rect) continue;
              const centre = (rect.top + rect.bottom) / 2;
              if (!lines.length || centre > lines[lines.length - 1].centre + 6) lines.push({ centre, words: 0 });
              lines[lines.length - 1].words += m[0].split('\\u00a0').length;
              last = m[0];
            }
          }
          if (lines.length >= 2 && lines[lines.length - 1].words === 1) orphans.push(el.tagName.toLowerCase() + ': "' + last + '" ends "' + el.textContent.trim().replace(/\\s+/g, ' ').slice(-50) + '"');
        }
        JSON.stringify({
          orphans,
          width: window.innerWidth,
          wide: document.documentElement.scrollWidth - window.innerWidth,
          broken: [...document.images].filter(i => !(i.complete && i.naturalWidth > 0)).map(i => (i.currentSrc || i.src).split('/').pop()),
          wrongLook: [...document.querySelectorAll('picture img')].filter(i => i.currentSrc.includes('-dark.') !== \(check.dark)).map(i => i.currentSrc.split('/').pop()),
          phoneShown: [...document.querySelectorAll('.phone-only')].filter(e => getComputedStyle(e).display !== 'none').map(e => e.textContent.trim().slice(0, 40)),
          macHidden: [...document.querySelectorAll('.computer-only')].filter(e => getComputedStyle(e).display === 'none').map(e => e.textContent.trim().slice(0, 40))
        })
        """
        web.evaluateJavaScript(js) { result, error in
            if let text = result as? String, let data = text.data(using: .utf8),
               let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let width = report["width"] as? Int, width != Int(check.width) {
                    self.problems.append("\(self.name(check)): laid out at \(width) px, not at the width asked for — this check is not to be trusted")
                }
                if let orphans = report["orphans"] as? [String], !orphans.isEmpty { self.problems.append("\(self.name(check)): a word alone on the last line: \(orphans.joined(separator: " | "))") }
                if let wide = report["wide"] as? Int, wide > 0 { self.problems.append("\(self.name(check)): scrolls sideways by \(wide) px") }
                if let broken = report["broken"] as? [String], !broken.isEmpty { self.problems.append("\(self.name(check)): pictures that do not load: \(broken.joined(separator: ", "))") }
                if let wrong = report["wrongLook"] as? [String], !wrong.isEmpty { self.problems.append("\(self.name(check)): the wrong variant for the look: \(wrong.joined(separator: ", "))") }
                if let shown = report["phoneShown"] as? [String], !shown.isEmpty { self.problems.append("\(self.name(check)): shown on a Mac, though for phones only: \(shown.joined(separator: " | "))") }
                if let hidden = report["macHidden"] as? [String], !hidden.isEmpty { self.problems.append("\(self.name(check)): hidden on a Mac: \(hidden.joined(separator: " | "))") }
            } else {
                self.problems.append("\(self.name(check)): no report (\(String(describing: error)))")
            }
            self.done += 1
            self.picture(check) { self.next() }
        }
    }

    func picture(_ check: Check, then: @escaping () -> Void) {
        guard let shots, let web else { then(); return }
        web.takeSnapshot(with: nil) { image, _ in
            let file = self.name(check).replacingOccurrences(of: "[^A-Za-z0-9]+", with: "-", options: .regularExpression)
            if let image, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: shots.appendingPathComponent(file + ".png"))
            }
            then()
        }
    }

    func finish() {
        print("\(done) checks: \(pages.count) pages, widths 320–1440 px, light and dark — in WebKit (Safari's engine)")
        if problems.isEmpty { print("no problems"); exit(0) }
        for problem in problems { print("  PROBLEM  \(problem)") }
        exit(1)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let checker = Checker(checks)
DispatchQueue.main.async { checker.next() }
DispatchQueue.main.asyncAfter(deadline: .now() + 900) { print("timed out"); exit(1) }
app.run()
