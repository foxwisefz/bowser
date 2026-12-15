import WebKit

/// Keep WebKit's selection and scroll targeting. Paint only the viewport, without
/// wrapping text nodes or changing the document's selection or layout.
@MainActor enum FindSpotlight {
    static let world = WKContentWorld.world(name: "Bowser.FindSpotlight")

    static func show(_ query: String, in page: WKWebView) {
        page.callAsyncJavaScript(script, arguments: ["query": query], in: nil, in: world) { _ in }
    }

    private static let script = #"""
    const old = globalThis.spotlight;
    if (old && old.query === query) return old.paint();
    old?.dispose();
    if (!query || !document.body) return;

    const canvas = document.createElement('canvas');
    canvas.setAttribute('aria-hidden', 'true');
    canvas.style.cssText = 'position:fixed!important;inset:0!important;width:100vw!important;height:100vh!important;pointer-events:none!important;z-index:2147483647!important;margin:0!important;padding:0!important;border:0!important';
    const ctx = canvas.getContext('2d');
    if (!ctx) return;
    document.documentElement.append(canvas);
    const controller = new AbortController();
    const options = {capture:true, passive:true, signal:controller.signal};
    const visible = new Set(), matches = new Map();
    let frame = 0;
    function schedule() {
      if (!frame) frame = requestAnimationFrame(paint);
    }
    const observer = new IntersectionObserver(entries => {
      for (const entry of entries) {
        if (entry.isIntersecting) visible.add(entry.target);
        else visible.delete(entry.target);
      }
      schedule();
    });
    // Only measure ranges for on-screen elements as the reader scrolls.
    const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
    const pattern = new RegExp(query.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'giu');
    for (let node; node = walker.nextNode();) {
      const el = node.parentElement;
      if (!el || el.matches('script,style,noscript,textarea,option')) continue;
      for (const hit of node.data.matchAll(pattern)) {
        if (!matches.has(el)) {
          matches.set(el, []);
          visible.add(el);
          observer.observe(el);
        }
        matches.get(el).push([node, hit.index, hit.index + hit[0].length]);
      }
    }
    const range = new Range();
    function paint() {
      cancelAnimationFrame(frame);
      frame = 0;
      const w = innerWidth, h = innerHeight, scale = Math.min(devicePixelRatio, 2);
      if (canvas.width !== Math.round(w*scale)) canvas.width = Math.round(w*scale);
      if (canvas.height !== Math.round(h*scale)) canvas.height = Math.round(h*scale);
      ctx.setTransform(scale,0,0,scale,0,0);
      ctx.clearRect(0,0,w,h);
      const selection = getSelection();
      const active = selection?.rangeCount ? selection.getRangeAt(0) : null;
      // WebKit may be searching inside a frame, a form control or a PDF.
      if (!active || active.collapsed || !active.getClientRects().length) return;
      ctx.fillStyle = 'rgba(20,22,26,.50)';
      ctx.fillRect(0,0,w,h);
      function reveal(r, current) {
        for (const rect of r.getClientRects()) {
          const {x,y,width,height} = rect;
          if (!width || !height || rect.bottom < 0 || rect.right < 0 || y > h || x > w) continue;
          ctx.save();
          ctx.beginPath();
          ctx.roundRect(x-2,y-1,width+4,height+2,3);
          ctx.clip();
          ctx.clearRect(x-2,y-1,width+4,height+2);
          ctx.fillStyle = current ? 'rgba(255,192,0,.42)' : 'rgba(255,235,110,.18)';
          ctx.fill();
          ctx.restore();
          if (current) {
            ctx.strokeStyle = '#ffbf00';
            ctx.lineWidth = 2;
            ctx.stroke();
          }
        }
      }
      for (const el of visible) {
        if (el.checkVisibility && !el.checkVisibility({visibilityProperty:true,opacityProperty:true})) continue;
        for (const [node,start,end] of matches.get(el)) {
          if (!node.isConnected || end > node.length || node.data.slice(start,end).toLowerCase() !== query.toLowerCase()) continue;
          range.setStart(node,start);
          range.setEnd(node,end);
          reveal(range,false);
        }
      }
      reveal(active,true);
    }
    function dispose() {
      observer.disconnect();
      controller.abort();
      cancelAnimationFrame(frame);
      canvas.remove();
      delete globalThis.spotlight;
    }
    globalThis.spotlight = {query, paint, dispose, canvas};
    addEventListener('scroll',schedule,options);
    addEventListener('resize',schedule,options);
    addEventListener('pagehide',dispose,options);
    paint();
    """#
}
