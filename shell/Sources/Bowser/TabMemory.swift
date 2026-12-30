import AppKit
import WebKit

/// A conservative working-set limit; protected pages may exceed it.
@MainActor final class TabMemory {
    static let shared = TabMemory()
    private var timer: Timer?
    private var pressure: DispatchSourceMemoryPressure?
    private var sweeping = false

    func start(afterPeriodicSweep: @escaping @MainActor @Sendable () async -> Void = {}) {
        guard timer == nil, SiteAppConfiguration.current == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            Task { @MainActor in
                await Self.shared.sweep(underPressure: false)
                await afterPeriodicSweep()
            }
        }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler {
            Task { @MainActor in await Self.shared.sweep(underPressure: true) }
        }
        source.resume()
        pressure = source
    }

    func sweep(underPressure: Bool) async {
        guard !sweeping else { return }
        sweeping = true
        defer { sweeping = false }
        if !underPressure && BrainBridge.shared.isConnected {
            let now = Date()
            for host in BrowserWindowController.all where host.profile.tabArchiveInterval != nil {
                for view in host.tabs {
                    do {
                        if try await host.archiveTabIfInactive(view, now: now, save: TabArchiveStore.shared.archive) {
                            await Task.yield()
                        }
                    }
                    catch {
                        NSLog("Bowser: could not save archived tab (%@)", error.localizedDescription)
                        break
                    }
                }
            }
        }
        await Self.sleepIdleTabs(Array(EngineView.live.values), now: Date(), underPressure: underPressure)
    }

    static func sleepIdleTabs(_ tabs: [EngineView], now: Date, underPressure: Bool) async {
        let loaded = tabs.filter { !$0.isSleeping && $0.pendingRestoreURL == nil && $0.currentURLString != nil }
        guard loaded.count > 4 else { return }
        let oldestFirst = loaded.sorted { $0.lastVisibleAt < $1.lastVisibleAt }
        var released = 0
        for (index, view) in oldestFirst.enumerated() {
            let remaining = loaded.count - released
            guard released < 2, remaining > 4 else { break }
            // During routine cleanup, protected pages don't displace recent tabs.
            if !underPressure && index >= loaded.count - 4 { break }
            let longIdle = !underPressure && remaining <= 8
            let idle: TimeInterval = underPressure ? 120 : (longIdle ? 1800 : 300)
            guard now.timeIntervalSince(view.lastVisibleAt) >= idle else { continue }
            if await view.sleepIfSafe(protectKept: longIdle) { released += 1 }
        }
    }

    static func allowsURL(_ url: URL) -> Bool {
        guard ["http", "https"].contains(url.scheme), let host = url.host?.lowercased() else { return false }
        // Editors and conferencing apps can hold state outside ordinary form fields.
        let protected = ["docs.google.com", "meet.google.com", "teams.microsoft.com", "zoom.us",
                         "figma.com", "notion.so", "office.com", "office.live.com", "canva.com"]
        return !protected.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    static let editTrackingScript = """
    (() => {
      // Stay subscribed after the first edit so browser undo never takes an editor's ⌘Z.
      function editorFocus(event) {
        if (!event.isTrusted) return;
        const editing = event.type === 'focusin' && event.composedPath().some(el =>
          el.isContentEditable || el.matches?.('input,textarea,select,canvas,[role="textbox"],[role="searchbox"]'));
        window.webkit.messageHandlers.bowserEdited.postMessage(editing ? "editor-in" : "editor-out");
      }
      addEventListener('focusin', editorFocus, true);
      addEventListener('focusout', editorFocus, true);
      const events = ['input', 'change', 'pointerdown', 'keydown'];
      let signal;
      // Leave the listeners armed: a later edit or ambiguous interaction must
      // still protect the document, including after a back/forward restoration.
      function reading(event) {
        if (window !== window.top || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return false;
        const el = event.target;
        if (!el?.closest || el.isContentEditable || el.getRootNode() !== document ||
            el.closest('a,button,label,input,select,textarea,summary,form,canvas,[role],[tabindex],[onclick],[draggable=true]')) return false;
        if (event.type === 'keydown')
          return (el === document.body || el === document.documentElement) &&
            ['PageDown','PageUp','ArrowDown','ArrowUp','Home','End',' '].includes(event.key);
        return event.type === 'pointerdown' && event.button === 0 &&
          el.matches('p,h1,h2,h3,h4,h5,h6,blockquote,pre,figcaption,article');
      }
      function interacted(event) {
        if (!event.isTrusted) return;
        // A drawing app can update its canvas without dispatching an input event.
        // composedPath includes the actual surface when a shadow host retargets the event.
        const edit = event.type === 'input' || event.type === 'change' ||
          event.target instanceof HTMLCanvasElement ||
          (event.target?.shadowRoot && event.composedPath().some(node => node instanceof HTMLCanvasElement));
        if (!edit && (signal || reading(event))) return;
        signal = edit ? 'edit' : 'gesture';
        window.webkit.messageHandlers.bowserEdited.postMessage(signal);
        if (edit) for (const name of events) removeEventListener(name, interacted, true);
      }
      for (const name of events) addEventListener(name, interacted, true);
      addEventListener('pageshow', event => {
        if (signal && event.isTrusted && event.persisted) window.webkit.messageHandlers.bowserEdited.postMessage(signal);
      });
    })();
    """

    static func pageIsSafe(_ view: WKWebView, forArchive: Bool = false) async -> Bool {
        await withCheckedContinuation { continuation in
            let result = SafetyResult(continuation)
            result.timeout = Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { result.finish(false) }
            }
            view.requestMediaPlaybackState { state in
                guard result.pending, state == .none || (forArchive && state == .paused) else { result.finish(false); return }
                view.evaluateJavaScript(forArchive ? archiveSafetyProbe : safetyProbe, in: nil, in: .defaultClient) { evaluation in
                    if case .success(let value) = evaluation { result.finish(value as? Bool == true) }
                    else { result.finish(false) }
                }
            }
        }
    }

    private final class SafetyResult {
        private var continuation: CheckedContinuation<Bool, Never>?
        var timeout: Task<Void, Never>?
        var pending: Bool { continuation != nil }
        init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }
        func finish(_ value: Bool) {
            guard let continuation else { return }
            self.continuation = nil
            timeout?.cancel(); timeout = nil
            continuation.resume(returning: value)
        }
    }

    private static let safetyProbe = documentProbe(protectedElements: "iframe,frame,audio,video,[contenteditable]:not([contenteditable=false])")
    private static let archiveSafetyProbe = documentProbe(protectedElements: "[contenteditable]:not([contenteditable=false])")

    private static func documentProbe(protectedElements: String) -> String { """
    (() => {
      const documents = [document];
      let template;
      while (documents.length) {
        const doc = documents.pop();
        if (doc.readyState !== 'complete' || doc.querySelector('\(protectedElements)')) return false;
        for (const e of doc.querySelectorAll('input,textarea,select')) {
          if (e.files && e.files.length) return false;
          if ('defaultChecked' in e && e.checked !== e.defaultChecked) return false;
          if (!e.options && e.value === e.defaultValue) continue;
          // Reparse the markup in an inert template. Cloning an input also copies its live value.
          // WebKit resolves implicit defaults such as a range's midpoint and a select's first option.
          template ??= document.implementation.createHTMLDocument('').createElement('template');
          template.innerHTML = e.outerHTML;
          const pristine = template.content.firstElementChild;
          if (e.value !== pristine.value) return false;
          if (e.options && Array.from(e.options).some((o, i) => o.selected !== pristine.options[i].selected)) return false;
        }
        for (const frame of doc.querySelectorAll('iframe,frame')) {
          if (frame.contentDocument) documents.push(frame.contentDocument);
        }
      }
      return true;
    })()
    """ }
}
