import AppKit
import WebKit

/// A kept page may still be redirected by the site. Guard user actions instead
/// of undoing URL observations, which would reload the page and lose its state.
@MainActor final class KeptPage {
    private var notice: NSVisualEffectView?
    private var showingSearch = false
    private var dismissal: Task<Void, Never>?
    var showingNotice: Bool { notice?.superview != nil }

    func dismiss() {
        dismissal?.cancel()
        dismissal = nil
        notice?.removeFromSuperview()
        notice = nil
    }

    func explain(in page: EngineView, search: Bool = false) {
        guard page.isKept else { return }
        if showingSearch != search { dismiss() }
        dismissal?.cancel()
        if notice == nil {
            let panel = NSVisualEffectView()
            panel.material = .hudWindow
            panel.blendingMode = .withinWindow
            panel.state = .active
            panel.wantsLayer = true
            panel.layer?.cornerRadius = 16
            panel.layer?.masksToBounds = true
            let image = NSImageView(image: NSImage(systemSymbolName: "pin.fill", accessibilityDescription: nil) ?? NSImage())
            image.contentTintColor = .labelColor
            let text = search ? "Page locked. Use ⌘K → Unkeep Tab to search here."
                : "Tab kept open. ⌘-click a link to open it in a new tab."
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = .systemFont(ofSize: 13, weight: .medium)
            let stack = NSStackView(views: [image, label])
            stack.spacing = 7
            page.addSubview(panel)
            panel.addSubview(stack)
            panel.translatesAutoresizingMaskIntoConstraints = false
            stack.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                panel.centerXAnchor.constraint(equalTo: page.centerXAnchor),
                panel.topAnchor.constraint(equalTo: page.topAnchor, constant: 52),
                panel.widthAnchor.constraint(lessThanOrEqualTo: page.widthAnchor),
                stack.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 14),
                stack.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -14),
                stack.topAnchor.constraint(equalTo: panel.topAnchor, constant: 9),
                stack.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -9)
            ])
            showingSearch = search
            notice = panel
            NSAccessibility.post(element: page, notification: .announcementRequested,
                userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
        dismissal = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(2.6)) } catch { return }
            self?.dismiss()
        }
    }

    func update(_ view: WKWebView, kept: Bool) {
        if !kept { dismiss() }
        view.evaluateJavaScript(kept ? Self.install : "window.__bowserReleaseKeptPage?.()",
                                in: nil, in: .page, completionHandler: nil)
    }

    // Installed on this web view only. Popups can share a content controller.
    // Capture links before client-side routers run. For card/button handlers
    // that write history directly, guard the write during the interaction.
    private static let install = #"""
    (() => {
      if (window.__bowserReleaseKeptPage) return;
      const controller = new AbortController();
      const options = {capture: true, signal: controller.signal};
      const blocked = (reason = 'navigation') => window.webkit.messageHandlers.bowserKeptNavigation.postMessage(reason);
      let until = 0;
      const interacting = () => performance.now() < until;
      const arm = () => { until = performance.now() + 750; };
      // A search router can replace its view immediately and write history
      // much later. Stop that intent before the page starts the transition.
      const searchFields = 'input:is([type="search"],[role="searchbox"],[name="q" i],[name="query" i],[name="search" i],[name^="search_" i],[name^="search-" i],[name="searchQuery" i])';
      function isSearchField(field) {
        if (!field?.matches?.('input') || !['text','search'].includes(field.type)) return false;
        return field.matches(searchFields) || !!field.closest('search,[role="search"]');
      }
      function sameTab(form, submitter) {
        const target = submitter?.getAttribute('formtarget') ?? form?.getAttribute('target') ??
          document.querySelector('base[target]')?.target ?? '';
        return ['', '_self', '_top', '_parent'].includes(target.toLowerCase());
      }
      function searchSubmit(form, submitter) {
        if (!form || form.method === 'dialog' || !sameTab(form, submitter)) return false;
        return form.matches('[role="search"]') || Array.from(form.elements).some(isSearchField);
      }
      function stopSearch(e) {
        e.preventDefault();
        e.stopImmediatePropagation();
        blocked('search');
      }
      function guardKey(e) {
        if (e.isComposing || e.keyCode === 229) return;
        if (e.key === 'Enter') {
          const field = e.composedPath()[0];
          if (isSearchField(field)) {
            const submitter = field.form?.querySelector('button:not([type]),button[type="submit"],input[type="submit"]');
            if (sameTab(field.form, submitter)) return stopSearch(e);
          }
        }
        if (e.type === 'keydown' && (e.key === 'Enter' || e.key === ' ')) arm();
      }
      for (const type of ['keydown', 'keypress', 'keyup']) addEventListener(type, guardKey, options);
      addEventListener('submit', e => {
        if (searchSubmit(e.target, e.submitter)) stopSearch(e);
      }, options);
      addEventListener('click', e => {
        if (e.button !== 0) return;
        if (e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
        // Stop router links before they can replace the visible content.
        // A control inside a clickable card still owns its own click.
        const control = e.composedPath().find(el => el.matches?.(
          'a[href],area[href],[role="link"],button,[role="button"],input,textarea,select,[contenteditable]'));
        if (control?.type === 'submit' && searchSubmit(control.form, control)) return stopSearch(e);
        if (!control?.matches('a[href],area[href],[role="link"]')) {
          arm();
          return;
        }
        if (control.hasAttribute('download')) return;
        const target = control.target || document.querySelector('base[target]')?.target || '_self';
        if (!['_self','_top','_parent'].includes(String(target).toLowerCase())) return;
        if (control.href) {
          const url = new URL(control.href, location.href);
          if (!['http:', 'https:', 'file:'].includes(url.protocol) || url.href === location.href) return;
        }
        e.preventDefault();
        e.stopImmediatePropagation();
        blocked();
      }, options);
      window.navigation?.addEventListener('navigate', e => {
        // Scripted redirects can also carry WebKit's userInitiated flag.
        const traversal = e.navigationType === 'traverse' && e.userInitiated;
        if (e.cancelable && e.downloadRequest == null && e.navigationType !== 'reload' &&
            (traversal || interacting()) && e.destination.url !== location.href) {
          e.preventDefault();
          blocked();
        }
      }, options);
      const undo = ['pushState', 'replaceState'].map(name => {
        const original = history[name];
        const descriptor = Object.getOwnPropertyDescriptor(history, name);
        function guarded(...args) {
          if (this === history && interacting() && args[2] != null &&
              new URL(args[2], location.href).href !== location.href) {
            blocked();
            return;
          }
          return original.apply(this, args);
        }
        history[name] = guarded;
        return () => {
          if (history[name] !== guarded) return;
          if (descriptor) Object.defineProperty(history, name, descriptor);
          else delete history[name];
        };
      });
      window.__bowserReleaseKeptPage = () => {
        controller.abort();
        undo.forEach(release => release());
        delete window.__bowserReleaseKeptPage;
      };
      addEventListener('pagehide', window.__bowserReleaseKeptPage, options);
    })()
    """#
}
