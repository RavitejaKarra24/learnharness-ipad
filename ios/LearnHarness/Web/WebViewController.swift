import UIKit
import UniformTypeIdentifiers
import WebKit

/// Hosts the LearnHarness web app served through the loopback tunnel and
/// supplies the native pieces the desktop shell normally provides.
final class WebViewController: UIViewController {
    private(set) var webView: WKWebView!
    private let model: AppModel
    private var origin: URL
    private var uploads: [String: BridgeConnection] = [:]
    private var folderReply: ((Any?, String?) -> Void)?
    private var folderTask: Task<Void, Never>?
    private var downloads: [WKDownload: URL] = [:]
    private var popups: [WKWebView: UIViewController] = [:]
    private var lastReloadSignal: Int

    init(origin: URL, model: AppModel) {
        self.origin = origin
        self.model = model
        self.lastReloadSignal = model.reloadSignal
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = model.themeBackground

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.defaultWebpagePreferences.preferredContentMode = .desktop
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        configuration.dataDetectorTypes = []
        configuration.applicationNameForUserAgent = "LearnHarnessiPad/1.0"
        let controller = configuration.userContentController
        if let url = Bundle.main.url(forResource: "lh-ipad-bridge", withExtension: "js"),
           let source = try? String(contentsOf: url, encoding: .utf8) {
            controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        }
        controller.addScriptMessageHandler(WeakMessageHandler(self), contentWorld: .page, name: "lhNative")

        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsLinkPreview = false
        webView.allowsBackForwardNavigationGestures = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bounces = false
        webView.isInspectable = true
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            // Shrinks above the on-screen keyboard so the composer stays visible.
            webView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
        view.keyboardLayoutGuide.usesBottomSafeArea = true
        webView.load(URLRequest(url: origin))
    }

    func update(origin newOrigin: URL) {
        applyTheme()
        if newOrigin != origin {
            origin = newOrigin
            webView.load(URLRequest(url: newOrigin))
        } else if model.reloadSignal != lastReloadSignal {
            lastReloadSignal = model.reloadSignal
            if webView.url == nil { webView.load(URLRequest(url: origin)) } else { webView.reload() }
        }
    }

    private func applyTheme() {
        view.backgroundColor = model.themeBackground
    }

    fileprivate func isTrustedPage(_ frame: WKFrameInfo) -> Bool {
        frame.isMainFrame && frame.securityOrigin.protocol == "http" && frame.securityOrigin.host == origin.host
            && frame.securityOrigin.port == (origin.port ?? 80)
    }

    private func isAppURL(_ url: URL) -> Bool {
        (url.scheme == "http" || url.scheme == "https") && url.host == origin.host && url.port == origin.port
    }

    private func present(alert: UIAlertController) {
        var top: UIViewController = self
        while let next = top.presentedViewController { top = next }
        if let popover = alert.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        top.present(alert, animated: true)
    }
}

// MARK: - Messages from the injected bridge script

extension WebViewController {
    fileprivate func handle(_ message: WKScriptMessage, reply: @escaping (Any?, String?) -> Void) {
        guard isTrustedPage(message.frameInfo), let body = message.body as? [String: Any], let op = body["op"] as? String else {
            reply(nil, "Not allowed"); return
        }
        switch op {
        case "upload.begin": beginUpload(body, reply: reply)
        case "upload.chunk": uploadChunk(body, reply: reply)
        case "upload.finish": finishUpload(body, reply: reply)
        case "upload.abort":
            if let id = body["id"] as? String { uploads.removeValue(forKey: id)?.close() }
            reply(true, nil)
        case "folder.choose": chooseFolder(reply: reply)
        case "appearance":
            model.applyAppearance(mode: body["mode"] as? String, background: body["background"] as? String)
            applyTheme()
            reply(true, nil)
        default: reply(nil, "Unknown operation \(op)")
        }
    }

    private func beginUpload(_ body: [String: Any], reply: @escaping (Any?, String?) -> Void) {
        guard let client = model.client, let batch = body["batch"] as? String, let path = body["path"] as? String,
              let size = (body["size"] as? NSNumber)?.int64Value, size >= 0 else { reply(nil, "Bad upload request"); return }
        let name = Self.safeFileName(path)
        Task { @MainActor in
            do {
                let connection = try await client.session("PUT \(batch) \(Data(name.utf8).base64URL) \(size)")
                let id = UUID().uuidString
                uploads[id] = connection
                reply(id, nil)
            } catch { reply(nil, error.localizedDescription) }
        }
    }

    private func uploadChunk(_ body: [String: Any], reply: @escaping (Any?, String?) -> Void) {
        guard let id = body["id"] as? String, let connection = uploads[id],
              let encoded = body["data"] as? String, let data = Data(base64Encoded: encoded) else { reply(nil, "Upload not found"); return }
        Task { @MainActor in
            do { try await connection.send(data); reply(true, nil) }
            catch { uploads.removeValue(forKey: id)?.close(); reply(nil, error.localizedDescription) }
        }
    }

    private func finishUpload(_ body: [String: Any], reply: @escaping (Any?, String?) -> Void) {
        guard let id = body["id"] as? String, let connection = uploads.removeValue(forKey: id) else { reply(nil, "Upload not found"); return }
        Task { @MainActor in
            defer { connection.close() }
            do {
                let parts = try await connection.readReply()
                guard let encoded = parts.first, let data = Data(base64URL: encoded) else { throw BridgeError.closed }
                reply(String(decoding: data, as: UTF8.self), nil)
            } catch { reply(nil, error.localizedDescription) }
        }
    }

    nonisolated static func safeFileName(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "∕").replacingOccurrences(of: "\0", with: "")
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "." || trimmed == ".." ? "attachment" : trimmed
    }
}

// MARK: - Paperclip › Folder: copy a whole folder to the Mac

extension WebViewController: UIDocumentPickerDelegate {
    private func chooseFolder(reply: @escaping (Any?, String?) -> Void) {
        guard folderReply == nil else { reply(nil, "A folder is already being chosen"); return }
        folderReply = reply
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        folderReply?(NSNull(), nil)
        folderReply = nil
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let reply = folderReply else { return }
        folderReply = nil
        guard let folder = urls.first, let client = model.client else { reply(NSNull(), nil); return }

        let progress = UIAlertController(title: "Sending folder to your Mac", message: "Preparing…", preferredStyle: .alert)
        // Enumeration and file reads stay off the main thread.
        let work = Task.detached(priority: .userInitiated) {
            try await FolderUploader(client: client, root: folder) { sent, total in
                Task { @MainActor in
                    let percent = total > 0 ? Int(Double(sent) * 100 / Double(total)) : 100
                    progress.message = "\(percent)% · \(ByteCountFormatter.string(fromByteCount: sent, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))"
                }
            }.run()
        }
        progress.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in work.cancel() })
        present(alert: progress)

        folderTask = Task { @MainActor in
            let result = await work.result
            if progress.presentingViewController != nil { progress.dismiss(animated: true) }
            folderTask = nil
            switch result {
            case .success(let path): reply(path, nil)
            case .failure(let error):
                if error is CancellationError { reply(NSNull(), nil); return }
                reply(nil, error.localizedDescription)
                let alert = UIAlertController(title: "Couldn’t send the folder", message: error.localizedDescription, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                present(alert: alert)
            }
        }
    }
}

/// Copies a picked folder (recursively, including empty subfolders) into one upload batch on the Mac.
struct FolderUploader {
    let client: BridgeClient
    let root: URL
    let progress: (Int64, Int64) -> Void

    static let maxFiles = 5000
    static let maxBytes: Int64 = 4 * 1024 * 1024 * 1024

    init(client: BridgeClient, root: URL, progress: @escaping (Int64, Int64) -> Void) {
        self.client = client
        self.root = root
        self.progress = progress
    }

    struct TooLarge: LocalizedError {
        var errorDescription: String? { "That folder is too large to send (limit \(FolderUploader.maxFiles) files / 4 GB)." }
    }

    func run() async throws -> String {
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }

        let rootName = WebViewController.safeFileName(root.lastPathComponent)
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .isPackageKey]
        var files: [(URL, String, Int64)] = []
        var folders: [String] = []
        var total: Int64 = 0
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        while let url = enumerator?.nextObject() as? URL {
            try Task.checkCancellation()
            let relative = url.path.replacingOccurrences(of: root.path, with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let values = try url.resourceValues(forKeys: Set(keys))
            if values.isDirectory == true && values.isPackage != true {
                folders.append(relative)
            } else {
                let size = Int64(values.fileSize ?? 0)
                files.append((url, relative, size))
                total += size
            }
            if files.count > Self.maxFiles || total > Self.maxBytes { throw TooLarge() }
        }

        let batch = "\(Self.stamp())-\(UUID().uuidString.prefix(4).lowercased())"
        let rootPath = try await mkdir(batch: batch, relative: rootName)
        for folder in folders { _ = try await mkdir(batch: batch, relative: "\(rootName)/\(folder)") }

        var sent: Int64 = 0
        progress(0, total)
        for (url, relative, size) in files {
            try Task.checkCancellation()
            let connection = try await client.session("PUT \(batch) \(Data("\(rootName)/\(relative)".utf8).base64URL) \(size)")
            defer { connection.close() }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var remaining = size
            while remaining > 0 {
                try Task.checkCancellation()
                guard let chunk = try handle.read(upToCount: Int(min(remaining, 1 << 20))), !chunk.isEmpty else { break }
                try await connection.send(chunk)
                remaining -= Int64(chunk.count)
                sent += Int64(chunk.count)
                progress(sent, total)
            }
            if remaining > 0 { throw BridgeError.closed } // file shrank while reading
            _ = try await connection.readReply()
        }
        return rootPath
    }

    private func mkdir(batch: String, relative: String) async throws -> String {
        let connection = try await client.session("MKDIR \(batch) \(Data(relative.utf8).base64URL)")
        defer { connection.close() }
        let reply = try await connection.readReply()
        guard let encoded = reply.first, let data = Data(base64URL: encoded) else { throw BridgeError.closed }
        return String(decoding: data, as: UTF8.self)
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}

// MARK: - Navigation, downloads, failures

extension WebViewController: WKNavigationDelegate, WKDownloadDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if action.shouldPerformDownload { decisionHandler(.download); return }
        guard let url = action.request.url else { decisionHandler(.allow); return }
        switch url.scheme?.lowercased() {
        case "http", "https":
            if action.targetFrame?.isMainFrame == true && !isAppURL(url) {
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        case "about", "blob", "data", "javascript":
            decisionHandler(.allow)
        default:
            // mailto:, tel:, other apps
            if action.navigationType == .linkActivated { UIApplication.shared.open(url) }
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        if !response.canShowMIMEType || disposition.lowercased().hasPrefix("attachment") {
            decisionHandler(.download)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Downloads-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(Self.safeFileName(suggestedFilename))
        downloads[download] = url
        return url
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let url = downloads.removeValue(forKey: download) else { return }
        let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = share.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        var top: UIViewController = self
        while let next = top.presentedViewController { top = next }
        top.present(share, animated: true)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloads.removeValue(forKey: download)
        let alert = UIAlertController(title: "Download failed", message: error.localizedDescription, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert: alert)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        reportLoadFailure(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        reportLoadFailure(error)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        model.pageDidLoad()
        #if DEBUG
        if ProcessInfo.processInfo.environment["LH_TEST_ATTACH"] == "1" { runAttachmentSelfTest() }
        #endif
    }

    #if DEBUG
    /// Simulator check: feeds a file through the real paperclip input and reports what the composer received.
    private func runAttachmentSelfTest() {
        let script = """
        await new Promise(r => setTimeout(r, 1500));
        const input = document.querySelector('[data-testid="attach-files-input"]');
        if (!input) return "no attach input";
        const transfer = new DataTransfer();
        transfer.items.add(new File([new Uint8Array(2_000_000).fill(65)], "ipad test.txt", { type: "text/plain" }));
        input.files = transfer.files;
        input.dispatchEvent(new Event("change", { bubbles: true }));
        for (let i = 0; i < 40; i++) {
            await new Promise(r => setTimeout(r, 250));
            const text = document.querySelector("[data-file-path-input]")?.textContent ?? "";
            if (text.includes("ipad test.txt")) return "composer: " + text;
        }
        return "timed out; composer: " + (document.querySelector("[data-file-path-input]")?.textContent ?? "(none)");
        """
        webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: .page) { result in
            print("[lh-test] attach: \(result)")
        }
    }
    #endif

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }

    private func reportLoadFailure(_ error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return } // interrupted by a download / policy
        model.pageFailedToLoad(error)
    }
}

// MARK: - Panels, popups, permissions

extension WebViewController: WKUIDelegate {
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, (url.scheme == "http" || url.scheme == "https"), !isAppURL(url) {
            UIApplication.shared.open(url)
            return nil
        }
        // Same-origin windows (e.g. a pop-out view): show in a sheet that shares the session.
        let popup = WKWebView(frame: .zero, configuration: configuration)
        popup.uiDelegate = self
        popup.navigationDelegate = self
        let host = UIViewController()
        host.view = popup
        host.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self, weak popup] _ in
            if let popup { self?.closePopup(popup) }
        })
        let navigation = UINavigationController(rootViewController: host)
        navigation.modalPresentationStyle = .pageSheet
        popups[popup] = navigation
        present(navigation, animated: true)
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) { closePopup(webView) }

    private func closePopup(_ popup: WKWebView) {
        popups.removeValue(forKey: popup)?.dismiss(animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        present(alert: alert)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
        present(alert: alert)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak alert] _ in completionHandler(alert?.textFields?.first?.text) })
        present(alert: alert)
    }

    /// Dictation: the page's own microphone capture. Only the LearnHarness page may ask.
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(origin.host == self.origin.host && origin.port == (self.origin.port ?? 80) ? .grant : .deny)
    }
}

/// WKUserContentController retains its handlers; this breaks the cycle.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var target: WebViewController?
    init(_ target: WebViewController) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
        guard let target else { replyHandler(nil, "Gone"); return }
        target.handle(message, reply: replyHandler)
    }
}
