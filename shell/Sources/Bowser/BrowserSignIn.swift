import AppKit
import SwiftUI
import AuthenticationServices
import Security
import WebKit

@MainActor enum BrowserSignIn {
    static let entitlement = "com.apple.developer.web-browser.public-key-credential"
    static var provisioned: Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, entitlement as CFString, nil) as? Bool == true
    }
    static var onePassword: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.1password.1password")
    }

    static func show(_ owner: BrowserWindowController) {
        guard let window = owner.window, window.attachedSheet == nil, let tab = owner.activeTab else { return }
        let sheet = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 410),
                            styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = "Passwords & Passkeys"
        let view = NSHostingView(rootView: SignInOptions(web: tab.webView) { [weak window, weak sheet] in
            if let sheet { window?.endSheet(sheet) }
        })
        sheet.contentView = view
        sheet.setContentSize(view.fittingSize)
        window.beginSheet(sheet)
    }

    // Report availability for the current origin without enumerating credentials
    // or starting an authentication ceremony.
    static func availability(_ web: WKWebView) async -> String? {
        guard let url = web.url, url.scheme == "https", let host = url.host,
              let result = try? await web.callAsyncJavaScript("""
                if (!isSecureContext || !window.PublicKeyCredential) return false;
                return await PublicKeyCredential.isConditionalMediationAvailable?.() === true;
                """, arguments: [:], in: nil, contentWorld: .defaultClient) as? Bool,
              url == web.url else { return nil }
        return "Passkey AutoFill on " + host + (result ? " is available." : " is unavailable.")
    }
}

struct SignInOptions: View {
    let web: WKWebView
    let close: () -> Void
    @State private var site: String?
    @State private var authorization: ASAuthorizationWebBrowserPublicKeyCredentialManager.AuthorizationState?
    @State private var failure: String?
    private let installed = BrowserSignIn.onePassword

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Passwords & Passkeys", systemImage: "person.badge.key.fill").font(.title2.bold())
            VStack(alignment: .leading, spacing: 8) {
                Text("Password AutoFill").font(.headline)
                Text("Choose your password manager in System Settings. macOS handles AutoFill across browser profiles.")
                Button("Open AutoFill Settings…") {
                    Task {
                        do { try await ASSettingsHelper.openCredentialProviderAppSettings() }
                        catch { failure = error.localizedDescription }
                    }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("1Password").font(.headline)
                if let installed {
                    Text("Turn on macOS AutoFill in 1Password → Settings → Autofill. Select 1Password in AutoFill Settings above.")
                    Text(verbatim: "Universal Autofill    ⌘\\     ·     Quick Access    " + (ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 ? "⌥⌘\\" : "⇧⌘Space"))
                        .font(.callout.weight(.medium))
                    Text("Universal Autofill needs Accessibility access for 1Password. Verify the website before filling.").font(.callout).foregroundStyle(.secondary)
                    HStack {
                        Button("Open 1Password") {
                            NSWorkspace.shared.openApplication(at: installed, configuration: .init())
                        }
                        Link("Setup guide", destination: URL(string: "https://support.1password.com/mac-universal-autofill/")!)
                    }
                } else {
                    Link("Get 1Password for Mac", destination: URL(string: "https://1password.com/downloads/mac/")!)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("Browser passkeys").font(.headline)
                if !BrowserSignIn.provisioned {
                    Text("This build is missing Apple’s browser passkey entitlement. Changing AutoFill settings won’t grant it.")
                } else if authorization == .authorized {
                    Text("Bowser has permission to use browser passkeys.")
                } else if authorization == .denied {
                    Text("Access was denied. Review Bowser’s passkey access in System Settings.")
                } else if authorization == .notDetermined {
                    Button("Allow Bowser to use passkeys…") {
                        Task {
                            let manager = ASAuthorizationWebBrowserPublicKeyCredentialManager()
                            authorization = await manager.requestAuthorizationForPublicKeyCredentials()
                        }
                    }
                }
                if let site { Text(site).foregroundStyle(.secondary) }
            }
            if let failure { Text(failure).foregroundStyle(.red) }
            HStack { Spacer(); Button("Done", action: close).keyboardShortcut(.defaultAction) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 414, alignment: .leading).padding(22)
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            if BrowserSignIn.provisioned {
                authorization = ASAuthorizationWebBrowserPublicKeyCredentialManager().authorizationStateForPlatformCredentials
            }
            site = await BrowserSignIn.availability(web)
        }
    }
}
