import UIKit
import WebKit

/// WKWebView shell around the Beam web app, plus what a web page can't do on its own: keep the
/// music going in the pocket (background audio mode, AppDelegate), real lock-screen and headset
/// buttons (NowPlaying), and Google sign-in, which Google refuses inside web views
/// (SignInHandoff), and pausing for calls / other apps / headphones out like a music app
/// (AudioFocus), the ride mic (microphone permission for the page) and saving songs to the Files
/// app (Downloads). The page reports what is playing through window.RideWaveApp.playback(json);
/// button presses come back through window.__rwNative(action) — the same bridge as Android.
final class WebViewController: UIViewController {

    private var webView: WKWebView!
    private let progress = UIProgressView(progressViewStyle: .bar)
    private let offline = UIStackView()
    private var progressWatch: NSKeyValueObservation?
    private let nowPlaying = NowPlaying()
    private let audioFocus = AudioFocus()
    private let signIn = SignInHandoff()
    private let downloads = Downloads()
    private let solo = NativeSolo()
    /// The phone's screen and CarPlay share one page and one player: CarPlay may connect first
    /// (the phone in a pocket), and then sets this up without a window.
    static let shared = WebViewController()
    var soloPlayer: NativeSolo { solo }

    /// window.RideWaveApp for the page (public/js/native.js). No update(): TestFlight / the App
    /// Store update this app, so the page never offers the APK here.
    private static let bridgeScript = """
    window.RideWaveApp = Object.assign(window.RideWaveApp || {}, {
      playback: function (json) { window.webkit.messageHandlers.rideWave.postMessage(String(json)); },
      versionCode: function () { return \(Config.build); }
    });
    """

    /// window.RideWaveApp.solo(json): the page hands solo listening to the app (NativeSolo, 1.11+).
    private static let soloScript = """
    window.RideWaveApp = Object.assign(window.RideWaveApp || {}, {
      solo: function (json) { window.webkit.messageHandlers.rideWaveSolo.postMessage(String(json)); }
    });
    """

    /// window.RideWaveApp.bars(color, light): the page's look (public/js/theme.js), so the status bar
    /// and the edges around the page match it, with dark status-bar text on a light look.
    private static let barsScript = """
    window.RideWaveApp = window.RideWaveApp || {};
    window.RideWaveApp.bars = function (color, light) {
      window.webkit.messageHandlers.rideWaveBars.postMessage(JSON.stringify({ color: String(color), light: !!light }));
    };
    window.RideWaveApp.haptic = function () { window.webkit.messageHandlers.rideWaveBars.postMessage('haptic'); };
    """

    private var lightPage = false
    private let tick = UISelectionFeedbackGenerator()
    override var preferredStatusBarStyle: UIStatusBarStyle { lightPage ? .darkContent : .lightContent }

    override func loadView() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default() // cookies + localStorage survive restarts
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        // The page detects the shell (and its version) from this suffix.
        config.applicationNameForUserAgent = "Mobile/15E148 RideWaveIOS/\(Config.version)"
        config.userContentController.add(WeakScriptHandler(self), name: "rideWaveBars")
        config.userContentController.addUserScript(WKUserScript(source: Self.barsScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if Config.nativeNowPlaying {
            config.userContentController.add(WeakScriptHandler(self), name: "rideWave")
            config.userContentController.addUserScript(WKUserScript(source: Self.bridgeScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        if Config.nativeSolo {
            config.userContentController.add(WeakScriptHandler(self), name: "rideWaveSolo")
            config.userContentController.addUserScript(WKUserScript(source: Self.soloScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }

        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = Config.background
        webView.scrollView.backgroundColor = Config.background
        // The page lays itself out under the notch (viewport-fit=cover) and scrolls inside its own
        // panes, so no automatic insets and no rubber-banding of the whole app.
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bounces = false
        webView.allowsBackForwardNavigationGestures = true
        #if DEBUG
        if #available(iOS 16.4, *) { webView.isInspectable = true } // Safari → Develop menu on a Mac
        #endif

        let root = UIView()
        root.backgroundColor = Config.background
        for v in [webView!, progress, offline] as [UIView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }

        progress.progressTintColor = Config.accent
        progress.trackTintColor = .clear
        progress.isHidden = true

        let title = UILabel()
        title.text = "Beam is unreachable"
        title.font = .preferredFont(forTextStyle: .headline)
        title.textColor = .white
        let body = UILabel()
        body.text = "Check your internet connection, or the radio may be offline."
        body.font = .preferredFont(forTextStyle: .subheadline)
        body.textColor = UIColor(red: 0xA2 / 255.0, green: 0xA2 / 255.0, blue: 0xAD / 255.0, alpha: 1)
        body.numberOfLines = 0
        body.textAlignment = .center
        let retry = UIButton(type: .system)
        retry.setTitle("Retry", for: .normal)
        retry.addTarget(self, action: #selector(reload), for: .touchUpInside)
        offline.axis = .vertical
        offline.alignment = .center
        offline.spacing = 12
        [title, body, retry].forEach(offline.addArrangedSubview)
        offline.backgroundColor = Config.background
        offline.isHidden = true

        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: root.topAnchor),
            webView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            progress.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            progress.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            progress.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            offline.topAnchor.constraint(equalTo: root.topAnchor),
            offline.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            offline.leadingAnchor.constraint(equalTo: root.layoutMarginsGuide.leadingAnchor),
            offline.trailingAnchor.constraint(equalTo: root.layoutMarginsGuide.trailingAnchor),
        ])
        offline.isLayoutMarginsRelativeArrangement = true
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        nowPlaying.cookies = webView.configuration.websiteDataStore.httpCookieStore
        solo.cookies = webView.configuration.websiteDataStore.httpCookieStore
        // A lock-screen / headset press is the listener deciding: it overrides waiting out a call.
        // Solo songs the app plays itself take them directly; a ride's go to the page.
        nowPlaying.onAction = { [weak self] action in
            self?.audioFocus.handBack {
                guard let self else { return }
                if self.solo.active { self.solo.remote(action) } else { self.dispatch(action) }
            }
        }
        nowPlaying.onSeek = { [weak self] at in
            guard let self, self.solo.active else { return }
            self.solo.seek(to: at)
        }
        nowPlaying.ownsLockScreen = { [weak self] in !(self?.solo.active ?? false) }
        nowPlaying.prepareCommands()
        // Calls and headphones: the app's own player if it has the solo queue, else the page. The
        // notes ("log:…") always go to the page's audio log.
        audioFocus.onAction = { [weak self] action in
            guard let self else { return }
            if self.solo.active && !action.hasPrefix("log:") {
                self.solo.focus(action)
                self.dispatch("log:solo \(action)")
            } else {
                self.dispatch(action)
            }
        }
        nowPlaying.onPlaying = { [weak self] playing in self?.audioFocus.pageState(playing: playing) }
        solo.onPlaying = { [weak self] playing in self?.audioFocus.nativeState(playing: playing) }
        solo.send = { [weak self] json in
            self?.webView.evaluateJavaScript("window.__rwSolo && window.__rwSolo(\(json))", completionHandler: nil)
        }
        // Back from the background: the page may have slept through songs; bring it up to date.
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.solo.report(full: true) }
        }
        audioFocus.onChange = { [weak self] in self?.nowPlaying.reassert() }
        downloads.note = { [weak self] msg in self?.dispatch("log:\(msg)") }
        progressWatch = webView.observe(\.estimatedProgress) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.showProgress() } // KVO fires on the main thread
        }
        loadFresh()
    }

    /// The page caches its own code (service worker) and runs an update only on the launch after it
    /// was downloaded. A new build of this app often comes with page fixes it relies on, so its first
    /// launch drops the cached page code (not sign-in or settings) and loads everything fresh.
    private func loadFresh() {
        let key = "pageCodeFreshFor"
        let build = "\(Config.version).\(Config.build)"
        guard UserDefaults.standard.string(forKey: key) != build else {
            webView.load(URLRequest(url: Config.startURL))
            return
        }
        let code: Set<String> = [WKWebsiteDataTypeServiceWorkerRegistrations, WKWebsiteDataTypeFetchCache,
                                 WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
        webView.configuration.websiteDataStore.removeData(ofTypes: code, modifiedSince: .distantPast) { [weak self] in
            UserDefaults.standard.set(build, forKey: key)
            self?.webView.load(URLRequest(url: Config.startURL))
        }
    }

    /// A lock-screen / headset button, forwarded to the page.
    private func dispatch(_ action: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: action, options: .fragmentsAllowed),
              let arg = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__rwNative && window.__rwNative(\(arg))", completionHandler: nil)
    }

    private func showProgress() {
        let p = webView.estimatedProgress
        progress.setProgress(Float(p), animated: p > 0)
        progress.isHidden = p >= 1
    }

    @objc private func reload() {
        offline.isHidden = true
        if webView.url == nil { webView.load(URLRequest(url: Config.radioURL)) } else { webView.reload() }
    }

    private func loadFailed(_ error: Error) {
        let e = error as NSError
        // Cancelled, or a navigation we took over ourselves (sign-in, links opened outside).
        if e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled { return }
        if e.domain == "WebKitErrorDomain" && e.code == 102 { return } // frame load interrupted by policy
        offline.isHidden = false
        progress.isHidden = true
    }

    private func startSignIn() {
        signIn.start(anchor: view.window) { [weak self] exchange in
            guard let exchange else { return } // closed the sheet: stay on the login page
            self?.webView.load(exchange)
        }
    }

    static func isInApp(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host?.lowercased() else { return false }
        return host == Config.inAppDomain || host.hasSuffix("." + Config.inAppDomain)
    }

    private func openOutside(_ url: URL) {
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }
}

extension WebViewController: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        switch url.scheme?.lowercased() {
        case "about", "blob", "data":
            return .allow
        case "http", "https":
            break
        default:
            openOutside(url) // tel:, mailto:, maps …
            return .cancel
        }
        // Embedded frames load in place; only where the whole app goes is our business.
        if action.targetFrame?.isMainFrame == false { return .allow }
        // A song being saved (<a download> on /api/download): a file to keep, not a page to show.
        if action.shouldPerformDownload && Self.isInApp(url) { return .download }
        if Self.isInApp(url) { return .allow } // the radio and sign-in stay in the app
        if SignInHandoff.isGoogleSignIn(url) {
            startSignIn()
            return .cancel
        }
        openOutside(url)
        return .cancel
    }

    /// A file the page can't show (an attachment, or a type WebKit has no viewer for) is saved
    /// instead of leaving a blank page: /api/download answers with Content-Disposition: attachment.
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard response.isForMainFrame, let url = response.response.url, Self.isInApp(url) else { return .allow }
        if !response.canShowMIMEType { return .download }
        if let http = response.response as? HTTPURLResponse,
           let disposition = http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased(),
           disposition.hasPrefix("attachment") { return .download }
        return .allow
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = downloads
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = downloads
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        offline.isHidden = true
        showProgress()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        progress.isHidden = true
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }

    /// iOS kills the page's process under memory pressure (often in the background): bring it back.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        reload()
    }
}

extension WebViewController: WKUIDelegate {
    /// target=_blank / window.open: ours in this view, anything else outside.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url {
            if Self.isInApp(url) { webView.load(action.request) } else { openOutside(url) }
        }
        return nil
    }

    /// The ride mic (public/js/voice.js → getUserMedia). Our own page gets the microphone; iOS
    /// still asks the person once, with NSMicrophoneUsageDescription from Info.plist. Without this
    /// WebKit asks on every page load, and without the plist key iOS ends the app at the first tap.
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        guard type == .microphone, origin.protocol == "https",
              let url = URL(string: "https://\(origin.host)"), Self.isInApp(url) else { return decisionHandler(.deny) }
        decisionHandler(.grant)
    }
}

extension WebViewController: WKScriptMessageHandler {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let origin = message.frameInfo.securityOrigin
        guard message.frameInfo.isMainFrame, origin.protocol == "https",
              let url = URL(string: "https://\(origin.host)"), Self.isInApp(url),
              let json = message.body as? String else { return }
        switch message.name {
        case "rideWaveBars" where json == "haptic": tick.selectionChanged() // tab change (public/js/tabswipe.js)
        case "rideWaveBars": applyBars(json: json)
        case "rideWaveSolo": solo.handle(json: json)
        default: nowPlaying.update(json: json)
        }
    }

    /// {color: "#rrggbb", light}: the page switched looks.
    private func applyBars(json: String) {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let hex = obj["color"] as? String, hex.count == 7, hex.hasPrefix("#"),
              let rgb = UInt32(hex.dropFirst(), radix: 16) else { return }
        let color = UIColor(red: CGFloat(rgb >> 16 & 0xFF) / 255, green: CGFloat(rgb >> 8 & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
        view.backgroundColor = color
        webView.backgroundColor = color
        webView.scrollView.backgroundColor = color
        lightPage = obj["light"] as? Bool ?? false
        setNeedsStatusBarAppearanceUpdate()
    }
}

/// WKUserContentController holds its handlers strongly; this keeps it from holding the controller.
private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}
