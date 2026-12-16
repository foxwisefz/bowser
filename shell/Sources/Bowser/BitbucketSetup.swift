import AppKit
import BowserSurfaceKit

extension Profile {
    var siteAccount: String { id + "." + Self.storeUUID(id: id, uuid: uuid).uuidString }
}

@MainActor enum BitbucketSetup {
    typealias Live = CommandPaletteState.Live
    static func results(_ profile: Profile) async -> [Live] {
        do {
            try await Task.sleep(for: .milliseconds(160))
            guard let connection = try await SiteVault.shared.connection(profile.siteAccount, BitbucketReads.service),
                  let repo = BitbucketReads(grant: connection.grant) else {
                return [Live("Connect Bitbucket", "Show my open PRs in " + profile.name, "Set up", .manage)]
            }
            let pulls = try await repo.mine(connection)
            let detail = repo.repository + "  ·  " + profile.name
            var rows = pulls.map {
                Live("#\($0.id)  " + String($0.title.prefix(240)), detail, "Open", .open(repo.web + "/\($0.id)"))
            }
            rows.append(Live(pulls.isEmpty ? "No open PRs by you" : "All repository pull requests",
                             detail, "Bitbucket", .repository(repo.web)))
            rows.append(Live("Manage Bitbucket", "Change repository or disconnect", profile.name, .manage))
            return rows
        } catch {
            return [Live("Couldn’t load open PRs", (error as? SiteActionError ?? .unavailable).localizedDescription,
                         "Manage", .manage)]
        }
    }

    static func present(_ owner: BrowserWindowController) async -> Bool {
        let profile = owner.profile
        let vault = SiteVault.shared
        do {
            let existing = try await vault.connection(profile.siteAccount, BitbucketReads.service)
            let current = existing.flatMap { BitbucketReads(grant: $0.grant) }
            let alert = NSAlert()
            alert.messageText = "Bitbucket · " + profile.name
            alert.informativeText = """
            Allow Bowser to read your account and open pull requests for one repository. Use an Atlassian API token with User Read and Pull requests Read permissions. The token stays in your Mac’s Keychain.
            """
            if current != nil {
                alert.informativeText += " Leave both credentials blank to keep this account for the same repository."
            }
            let repo = NSTextField(string: current?.repository ?? BitbucketReads.suggestion(owner.activeTab?.currentURLString ?? "") ?? "")
            let email = NSTextField()
            let token = NSSecureTextField()
            let observe = NSButton(checkboxWithTitle: "Suggest this action from Bitbucket network activity", target: nil, action: nil)
            observe.state = existing?.grant.observe == true ? .on : .off
            let stack = NSStackView()
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 6
            for (label, field) in [("Workspace/repository", repo), ("Atlassian email", email), ("API token", token)] {
                stack.addArrangedSubview(NSTextField(labelWithString: label))
                field.placeholderString = label
                field.setAccessibilityLabel(label)
                field.widthAnchor.constraint(equalToConstant: 380).isActive = true
                stack.addArrangedSubview(field)
            }
            stack.addArrangedSubview(observe)
            stack.frame.size = stack.fittingSize
            alert.accessoryView = stack
            alert.addButton(withTitle: current == nil ? "Connect" : "Save")
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Get API token…")
            if existing != nil { alert.addButton(withTitle: "Disconnect") }
            alert.window.initialFirstResponder = repo.stringValue.isEmpty ? repo : email
            switch alert.runModal() {
            case .alertThirdButtonReturn:
                owner.openTab().load(urlString: "https://id.atlassian.com/manage-profile/security/api-tokens")
                return false
            case NSApplication.ModalResponse(rawValue: 1003):
                try await vault.revoke(profile.siteAccount, BitbucketReads.service)
                return false
            case .alertFirstButtonReturn:
                guard let target = BitbucketReads(repo.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    throw SiteActionError.unavailable
                }
                let connection: SiteConnection
                if var saved = existing, target.repository == current?.repository,
                   email.stringValue.isEmpty, token.stringValue.isEmpty {
                    saved.observe(observe.state == .on)
                    connection = saved
                } else {
                    connection = try SiteConnection(grant: target.grant(observe: observe.state == .on),
                        email: email.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                        token: token.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
                    token.stringValue = ""
                    if existing != nil {
                        // A typo must not destroy an existing connection.
                        _ = try await target.mine(connection)
                    }
                }
                try await vault.save(connection, profile: profile.siteAccount)
                return true
            default: return false
            }
        } catch {
            NSAlert(error: error).runModal()
            return false
        }
    }
}
