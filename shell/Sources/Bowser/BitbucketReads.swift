import WebKit
import BowserSurfaceKit

enum BitbucketReads {
    static let service = SiteService(website: "bitbucket.org", api: "api.bitbucket.org")
    static let dashboard = URL(string: "https://bitbucket.org/dashboard/overview")!

    static func matches(_ query: String) -> Bool {
        let text = query.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return text.range(of: #"^:?(?:(?:show|list|find)(?: me)? )?(?:my )?(?:open )?(?:prs|pull requests)$"#, options: .regularExpression) != nil
    }

    struct Pull: Decodable {
        let repo, id, title: String
    }

    static func dashboardURL(_ address: String) -> URL {
        guard let url = URL(string: address), service.accepts(url, host: service.website) else { return dashboard }
        let parts = url.path.split(separator: "/")
        guard parts.count >= 2, let workspace = parts.first.map(String.init),
              workspace.range(of: #"^[a-zA-Z0-9_-][a-zA-Z0-9_.-]*$"#, options: .regularExpression) != nil,
              !["account", "dashboard", "workspace", "product", "site"].contains(workspace)
        else { return dashboard }
        return URL(string: "https://bitbucket.org/\(workspace)/workspace/overview/") ?? dashboard
    }

    @MainActor static func results(_ profile: Profile, store: WKWebsiteDataStore, dashboard: URL) async -> [CommandPaletteState.Live] {
        typealias Live = CommandPaletteState.Live
        let reader = SiteSessionReader(service: service) { url in
            url.host == "id.atlassian.com" || url.path.hasPrefix("/account/signin")
        }
        do {
            try await Task.sleep(for: .milliseconds(160))
            let (page, pulls) = try await reader.read([Pull].self, from: dashboard, store: store, ready: {
                $0.path == "/dashboard/overview" || $0.path.hasSuffix("/workspace/overview")
            }, script: script)
            var rows = pulls.map {
                Live("#\($0.id)  " + $0.title, $0.repo + "  ·  " + profile.name, "Open",
                     .open("https://bitbucket.org/\($0.repo)/pull-requests/\($0.id)"))
            }
            rows.append(Live(rows.isEmpty ? "No open PRs on your dashboard" : "Your pull requests",
                             "Bitbucket dashboard  ·  " + profile.name, "Bitbucket", .repository(page.absoluteString)))
            return rows
        } catch SiteSessionReader.Failure.signedOut {
            return [Live("Sign in to Bitbucket", "Continue in " + profile.name, "Bitbucket", .repository(dashboard.absoluteString))]
        } catch {
            return [Live("Open Bitbucket dashboard", "Couldn’t verify your PRs in " + profile.name,
                         "Bitbucket", .repository(dashboard.absoluteString))]
        }
    }

    // Restrict extraction to Bitbucket’s own authored section, never nearby
    // review queues or recently closed tables.
    static let script = #"""
(() => {
  const table = [...document.querySelectorAll('table')].find(t =>
    /^your pull requests(?:\s*\(\d+\))?$/i.test(t.tHead?.rows[0]?.cells[0]?.innerText.trim() || ''))
  if (!table || table.closest('[aria-busy=true]')) return null
  const found = new Map()
  for (const body of table.tBodies) for (const row of body.rows) {
    if (row.closest('[hidden],[aria-hidden=true]')) continue
    const labels = row.innerText.split(/[\n\t]/).map(s => s.trim())
    if (labels.some(t => /^(draft|merged|declined|closed|superseded)$/i.test(t))) continue
    for (const link of row.querySelectorAll('a[href]')) {
      const title = link.innerText.trim().replace(/\s+/g,' ').slice(0,240)
      if (!title || link.origin !== 'https://bitbucket.org' || link.username || link.password) continue
      const parts = link.pathname.match(/^\/([\w.-]+\/[\w.-]+)\/pull-requests\/([1-9]\d*)\/?$/)
      if (!parts) continue
      found.set(link.pathname, {repo: parts[1], id: parts[2], title})
      break
    }
  }
  if (!found.size && !/no (?:open )?pull requests|you (?:don't|don’t|have no|haven’t)/i.test(table.innerText)) return null
  return JSON.stringify([...found.values()])
})()
"""#
}
