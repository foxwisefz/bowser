import AppKit
import WebKit

extension EngineView {
    static func mayPromptForHTTP(_ space: URLProtectionSpace, page: URL?, failures: Int) -> Bool {
        !space.isProxy() && space.protocol == "https" && failures < 3 &&
            page?.scheme == "https" && page?.host == space.host && (page?.port ?? 443) == space.port
    }

    private func interactiveWindow(for sender: WKWebView) -> NSWindow? {
        guard webView === sender, let window = sender.window, window.isVisible,
              window.attachedSheet == nil, !window.isMiniaturized,
              BrowserWindowController.host(of: webviewId)?.activeTab === self else { return nil }
        return window
    }

    private func present(_ alert: NSAlert, from sender: WKWebView, reply: @escaping @MainActor (Bool) -> Void) {
        guard cancelWebsiteDialog == nil, let host = interactiveWindow(for: sender) else { reply(false); return }
        var settled = false
        let finish: @MainActor (Bool) -> Void = { [weak self] accepted in
            guard !settled else { return }
            settled = true
            self?.cancelWebsiteDialog = nil
            reply(accepted)
        }
        cancelWebsiteDialog = { [weak host] in
            finish(false)
            if let host, host.attachedSheet === alert.window { host.endSheet(alert.window, returnCode: .abort) }
        }
        alert.beginSheetModal(for: host) { [weak self, weak sender] response in
            finish(response == .alertFirstButtonReturn && self != nil && self?.webView === sender)
        }
    }

    private func websiteAlert(_ message: String, _ frame: WKFrameInfo, cancelable: Bool) -> NSAlert {
        let alert = NSAlert()
        let origin = frame.securityOrigin
        let scheme = origin.protocol
        let name = origin.host.isEmpty ? (scheme == "file" ? "Local file" : "Embedded page")
            : scheme + "://" + origin.host + (origin.port == 0 ? "" : ":\(origin.port)")
        alert.messageText = "Message from " + name
        alert.informativeText = String(message.prefix(4096))
        alert.addButton(withTitle: "OK")
        if cancelable { alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}" }
        return alert
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable () -> Void) {
        present(websiteAlert(message, frame, cancelable: false), from: webView) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) {
        present(websiteAlert(message, frame, cancelable: true), from: webView, reply: completionHandler)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (String?) -> Void) {
        let alert = websiteAlert(prompt, frame, cancelable: true)
        let field = NSTextField(frame: NSRect(x: 0,y: 0,width: 320,height: 24))
        field.stringValue = defaultText ?? ""
        field.setAccessibilityLabel("Response")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        present(alert, from: webView) { completionHandler($0 ? field.stringValue : nil) }
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest].contains(space.authenticationMethod)
        else { completionHandler(.performDefaultHandling, nil); return }
        guard Self.mayPromptForHTTP(space, page: webView.url, failures: challenge.previousFailureCount) else {
            completionHandler(.cancelAuthenticationChallenge, nil); return
        }
        let alert = NSAlert()
        alert.messageText = "Sign in to " + space.host + (space.port == 443 ? "" : ":\(space.port)")
        alert.informativeText = challenge.previousFailureCount > 0 ? "Sign-in failed. Check your username and password." :
            "This website requires HTTP authentication."
        let username = NSTextField(string: "")
        let password = NSSecureTextField(string: "")
        username.placeholderString = "Username"
        password.placeholderString = "Password"
        let stack = NSStackView(views: [username,password])
        stack.orientation = .vertical
        stack.frame = NSRect(x: 0,y: 0,width: 310,height: 58)
        for field in [username,password] { field.widthAnchor.constraint(equalToConstant: 310).isActive = true }
        alert.accessoryView = stack
        alert.addButton(withTitle: "Sign In")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = username
        present(alert, from: webView) { accepted in
            defer { password.stringValue = "" }
            guard accepted else { completionHandler(.cancelAuthenticationChallenge,nil); return }
            completionHandler(.useCredential, URLCredential(user: username.stringValue, password: password.stringValue, persistence: .none))
        }
    }

    func printPage() {
        guard let host = interactiveWindow(for: webView), !isHistoryPage else { return }
        let operation = webView.printOperation(with: NSPrintInfo.shared.copy() as! NSPrintInfo)
        operation.runModal(for: host, delegate: nil, didRun: nil, contextInfo: nil)
    }

    // Optional macOS WebKit callbacks. File > Print also works without the print SPI.
    @objc(_webView:printFrame:)
    func websitePrint(_ sender: WKWebView, frame: AnyObject) {
        if webView === sender { printPage() }
    }

    @objc(_webView:runBeforeUnloadConfirmPanelWithMessage:initiatedByFrame:completionHandler:)
    func confirmDeparture(_ sender: WKWebView, message: String, frame: WKFrameInfo,
                          completion: @escaping (Bool) -> Void) {
        let alert = websiteAlert("Changes you made may not be saved.", frame, cancelable: true)
        alert.buttons[0].title = "Leave Page"
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].title = "Stay"
        alert.buttons[1].keyEquivalent = "\r"
        present(alert, from: sender) { completion($0) }
    }

    @objc(_webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:)
    func requestLocation(_ sender: WKWebView, origin: WKSecurityOrigin, frame: WKFrameInfo,
                         decision: @escaping (WKPermissionDecision) -> Void) {
        guard let site = SitePermissionKey.origin(origin),
              SitePermissionKey.validRequest(top: SitePermissionKey.origin(sender.url), request: site,
                                             frame: SitePermissionKey.origin(frame.securityOrigin)) else {
            decision(.deny); return
        }
        let alert = NSAlert()
        alert.messageText = "Allow \(site) to use your location?"
        alert.informativeText = "The website can use your location while this page is open."
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Don’t Allow").keyEquivalent = "\u{1b}"
        present(alert, from: sender) { decision($0 ? .grant : .deny) }
    }
}
