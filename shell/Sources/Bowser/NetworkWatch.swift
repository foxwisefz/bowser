import Foundation
import CryptoKit

/// Trusted, fixed observer code only. Never inject a mod's code at document start.
struct NetworkWatch: Equatable {
    let host: String
    let owner: String
    let rule: [String: String]
    let token: String

    init?(host: String?, owner: String?, rule: [String: String]) {
        guard let host, let owner, let id = rule["id"], !id.isEmpty,
              let endpoint = rule["endpoint"], let url = URL(string: endpoint),
              let kind = rule["transport"], ["websocket", "sse", "fetch", "xhr"].contains(kind),
              url.scheme == (kind == "websocket" ? "wss" : "https"), url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              let event = rule["event"] else { return nil }
        self.host = host
        self.owner = owner
        self.rule = rule
        let key = [host, owner, id, endpoint, kind, event].joined(separator: "\0")
        token = Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
    }

    static func source(_ watches: [NetworkWatch]) -> String? {
        guard !watches.isEmpty else { return nil }
        let descriptors = watches.map { watch in
            ["host": watch.host, "token": watch.token, "endpoint": watch.rule["endpoint"]!,
             "kind": watch.rule["transport"]!, "event": watch.rule["event"]!]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: descriptors),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return """
        (() => {
          if (location.protocol !== 'https:' || location.port) return;
          const rules = \(json).filter(r => r.host === location.hostname);
          if (!rules.length) return;
          const URLClass = URL;
          const matching = (kind, value) => {
            if (!value) return [];
            try {
              const url = new URLClass(value, document.baseURI);
              return rules.filter(r => r.kind === kind && r.key === url.origin + url.pathname);
            } catch { return []; }
          };
          for (const r of rules) {
            const url = new URLClass(r.endpoint);
            r.key = url.origin + url.pathname;
          }
          const has = kind => rules.some(r => r.kind === kind);
          function signal(r, status) {
            // Coalesce bursts per subscription, keeping the latest HTTP status.
            r.status = status;
            if (r.timer) return;
            r.timer = setTimeout(() => {
              r.timer = null;
              try { window.webkit.messageHandlers.bowserNetwork.postMessage({token:r.token, status:r.status}); } catch {}
            }, 100);
          }
          for (const [name, kind] of [['WebSocket','websocket'], ['EventSource','sse']]) {
            if (!has(kind) || !window[name]) continue;
            window[name] = new Proxy(window[name], {construct(target,args,ctor) {
              const stream = Reflect.construct(target,args,ctor);
              for (const rule of matching(kind,stream.url)) {
                stream.addEventListener(rule.event, event => {
                  if (event.isTrusted && event instanceof MessageEvent) signal(rule, null);
                });
              }
              return stream;
            }});
          }
          if (has('fetch') && window.fetch) {
            window.fetch = new Proxy(window.fetch, {apply(target,receiver,args) {
              const request = Reflect.apply(target,receiver,args);
              request.then(response => {
                for (const rule of matching('fetch', response.url)) signal(rule,response.status);
              }, () => {});
              return request;
            }});
          }
          if (has('xhr') && window.XMLHttpRequest) {
            const observed = new WeakSet();
            const proto = XMLHttpRequest.prototype;
            proto.send = new Proxy(proto.send, {apply(target,xhr,args) {
              if (!observed.has(xhr)) {
                observed.add(xhr);
                xhr.addEventListener('load', () => {
                  for (const rule of matching('xhr',xhr.responseURL)) signal(rule,xhr.status);
                });
              }
              return Reflect.apply(target,xhr,args);
            }});
          }
        })();
        """
    }
}
