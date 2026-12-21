import Foundation
import WebKit

enum HistoryCapture {
    @MainActor static func previewConfiguration(bounds: CGRect, scale: CGFloat) -> WKSnapshotConfiguration {
        let configuration = WKSnapshotConfiguration()
        configuration.rect = bounds
        // WebKit measures snapshotWidth in points, including on Retina displays.
        configuration.snapshotWidth = NSNumber(value: 480 / max(1, scale))
        configuration.afterScreenUpdates = false
        return configuration
    }
    static let validatePreview = """
    (() => {
      if (document.visibilityState !== 'visible') return false;
      for (const el of document.querySelectorAll('input,textarea,[contenteditable]:not([contenteditable="false"]),[role="textbox"],[data-private],[data-sensitive],video,iframe,object,embed')) {
        if (el.matches('input[type=password]')) return false;
        if (el.matches('input:not([type]),input[type=text],input[type=search]') && !el.value) continue;
        const r = el.getBoundingClientRect(), s = getComputedStyle(el);
        if (r.width > 0 && r.height > 0 && r.bottom > 0 && r.right > 0 && r.top < innerHeight && r.left < innerWidth && s.visibility !== 'hidden' && s.display !== 'none') return false;
      }
      return true;
    })()
    """
    @MainActor static let world = WKContentWorld.world(name: "BowserHistory")
    /// Installed only in an enabled, foreground page. Observers are disconnected
    /// when it leaves the foreground. Scroll callbacks never read layout or text.
    static let script = #"""
    (() => {
      if (globalThis.__bowserHistory) return;
      const maxObserved = 400, maxText = 2200;
      let active = false, token = '', observer, mutations, timer, scanTimer, settleTimer, dirtyTimer;
      let recall = true, images = false, lastScroll = -Infinity, lastImage = -Infinity, lastSend = 0;
      let observed = new Set(), visible = new Set(), pending = new Map(), fingerprints = new WeakMap();
      let scans = [];
      const dirty = new Set();
      const sensitive = 'input,textarea,select,[contenteditable]:not([contenteditable="false"]),[role="textbox"],[data-private],[data-sensitive]';
      const ignored = 'script,style,noscript,template,svg,' + sensitive;
      const local = location.protocol === 'file:';
      const mail = location.origin === 'https://mail.google.com';
      const candidates = mail ? 'tr.zA' : 'article,[role="article"],p,h1,h2,h3,li,img,button,header' +
        (local ? ',blockquote,figcaption,pre,td,dd,dt,h4,h5,h6,div:not(:has(*))' : '');
      function clean(s,n=maxText) { return String(s || '').replace(/\s+/g,' ').trim().slice(0,n); }
      function safeURL(raw) {
        try { const u = new URL(raw,location.href); return /^https?:$/.test(u.protocol) && !u.username && !u.password ? u.href.slice(0,4096) : null; } catch { return null; }
      }
      function textOf(el) {
        if (el.closest(ignored) || el.closest('[hidden],[aria-hidden="true"]')) return '';
        const walker = document.createTreeWalker(el, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
          acceptNode(n) {
            if (n.nodeType === 1) {
              if(n.matches(ignored + ',[hidden],[aria-hidden="true"]')) return NodeFilter.FILTER_REJECT;
              const style=getComputedStyle(n);
              return style.display==='none' || style.visibility==='hidden' || style.opacity==='0' ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_SKIP;
            }
            return NodeFilter.FILTER_ACCEPT;
          }
        });
        let out = '', n, count = 0;
        while ((n=walker.nextNode()) && count++ < 180 && out.length < maxText) out += ' ' + n.textContent;
        return clean(out);
      }
      function color(raw) {
        const m = raw.match(/^rgba?\(([^)]+)\)/); if (!m) return null;
        const v = m[1].split(/[\s,/]+/).map(Number); if (v.length > 3 && v[3] < .2) return null;
        const r=v[0]/255,g=v[1]/255,b=v[2]/255, hi=Math.max(r,g,b),lo=Math.min(r,g,b),d=hi-lo;
        if (hi < .16) return 'black'; if (lo > .88) return 'white';
        if (d < .12) return 'gray';
        let h = hi===r ? ((g-b)/d)%6 : hi===g ? (b-r)/d+2 : (r-g)/d+4;
        h=(h*60+360)%360;
        if (h<15 || h>=345) return 'red'; if (h<45) return hi<.55 ? 'brown' : 'orange';
        if (h<70) return 'yellow'; if (h<165) return 'green'; if (h<200) return 'cyan';
        if (h<260) return 'blue'; if (h<295) return 'purple'; return 'pink';
      }
      function appearance(el) {
        const backgrounds=new Set(), accents=new Set();
        let nodes=[document.body,el,...Array.from(visible).slice(0,22)].filter(Boolean);
        for (const n of nodes) {
          if (!n.isConnected || n.closest(sensitive)) continue;
          const s=getComputedStyle(n);
          const bg=color(s.backgroundColor), fg=color(s.color), border=color(s.borderTopColor);
          if (bg) backgrounds.add(bg);
          for (const c of [bg,fg,parseFloat(s.borderTopWidth)>0 ? border : null]) if(c && !['white','black','gray'].includes(c)) accents.add(c);
        }
        return clean([backgrounds.size ? [...backgrounds].join(', ')+' backgrounds' : '', accents.size ? [...accents].join(', ')+' accents' : ''].filter(Boolean).join('; '),500);
      }
      // A recycled row must keep the same permalink in view for the entire dwell.
      const isX = location.protocol === 'https:' && /^(www\.)?x\.com$/.test(location.hostname);
      const exposures = new Map();
      const recent = new Map();
      function cancelExposure(el) {
        clearTimeout(exposures.get(el)?.timer);
        exposures.delete(el);
      }
      function identity(el) {
        if (mail) {
          const account = location.pathname.match(/^\/mail\/u\/(\d+)\/?$/);
          const id = el.querySelector('[data-legacy-thread-id]')?.getAttribute('data-legacy-thread-id');
          if (!account || !el.matches('tr.zA') || !/^[0-9a-f]{12,24}$/i.test(id||'') ||
              !/^#(?:inbox|all|starred|important|sent|category|label|search)(?:\/|$)/.test(location.hash)) return null;
          return {url:location.origin+'/mail/u/'+account[1]+'/#all/'+id};
        }
        if (!el.matches('article,[role="article"]')) return null;
        const stamp = el.querySelector('time')?.closest('a[href]');
        const link = stamp || el.querySelector('a[rel~="bookmark"],a[itemprop="url"]');
        if (!link) return null;
        const href = safeURL(link.href);
        if (!href) return null;
        const u = new URL(href);
        if (u.origin !== location.origin) return null;
        if (isX) {
          const match = u.pathname.match(/^\/(\w{1,15})\/status\/(\d+)\/?$/);
          if (!match || !el.matches('[data-testid="tweet"]') || el.closest('[data-testid="placementTracking"]')) return null;
          return {url: 'https://x.com/'+match[1]+'/status/'+match[2], handle:'@'+match[1]};
        }
        return {url:href};
      }
      function exposed(el) {
        if (!el.isConnected || !visible.has(el) || document.visibilityState !== 'visible' ||
            el.closest(ignored + ',[hidden],[aria-hidden="true"]')) return false;
        if (el.checkVisibility && !el.checkVisibility({checkOpacity:true,checkVisibilityCSS:true})) return false;
        const r = el.getBoundingClientRect(), top=Math.max(0,r.top), bottom=Math.min(innerHeight,r.bottom);
        const left=Math.max(0,r.left), right=Math.min(innerWidth,r.right);
        return bottom-top >= Math.min(innerHeight,r.height)*.4 && right-left >= r.width*.5 &&
          el.contains(document.elementFromPoint((left+right)/2,(top+bottom)/2));
      }
      function dwell(el,post) {
        if (exposures.get(el)?.url === post.url) return;
        cancelExposure(el);
        if (!exposed(el)) return;
        const timer = setTimeout(()=>{
          exposures.delete(el);
          if (!active || !exposed(el) || identity(el)?.url !== post.url ||
              el.querySelector('[data-private],[data-sensitive],[contenteditable="true"],input[type=password]')) return;
          if (mail) {
            const sender = el.querySelector('.yW [email],.yW [name]');
            const subject = el.querySelector('.bog');
            if (!sender || !subject) return;
            const title = clean(textOf(sender),120), text = clean(textOf(subject),400);
            if (!title || !text) return;
            const record = {url:post.url,title,text,appearance:'Gmail thread',image:null,post:true};
            queuePost(record,el,null);
            return;
          }
          const message = isX ? el.querySelector('[data-testid="tweetText"]') : el;
          const author = isX ? el.querySelector('[data-testid="User-Name"]') : el.querySelector('[rel="author"],[itemprop="author"]');
          const name = author ? clean(textOf(author).split('@')[0],80) : '';
          const title = isX ? clean(name+' '+post.handle,120) : clean(name || document.title,180);
          const avatar = el.querySelector('img[src*="/profile_images/"],[data-testid^="UserAvatar"] img,img[alt*="avatar" i]');
          const media = el.querySelector('[data-testid="tweetPhoto"] img,img[src*="/media/"]');
          const img = avatar || media;
          const text = clean([message ? textOf(message) : '',media && !/^image$/i.test(media.alt) ? media.alt : ''].join(' '));
          if (!text && !media && !el.querySelector('video')) return;
          queuePost({url:post.url,title,text:text||'Media post',appearance:isX?'X post':'Feed post',image:null,post:true},el,img);
        },650);
        exposures.set(el,{timer,url:post.url});
      }
      function queuePost(record,el,img) {
        const fingerprint = record.url+'\n'+record.text;
        if (performance.now()-(recent.get(fingerprint) ?? -Infinity)<60000) return;
        recent.set(fingerprint,performance.now());
        if (recent.size>300) recent.delete(recent.keys().next().value);
        pending.set(fingerprint,{record,el,img,src:img?.currentSrc});
        while(pending.size>32) pending.delete(pending.keys().next().value);
        schedule();
      }
      function capture(el, styling=false) {
        if (mail) {
          const thread = recall && identity(el);
          if(thread) dwell(el,thread); else cancelExposure(el);
          return;
        }
        if (!local && (isX || (el.matches('article,[role="article"]') && el.querySelector('time')))) {
          const article = el.closest('article,[role="article"]');
          if (article) {
            const post = identity(article);
            if (post) { if (recall) dwell(article,post); return; }
            cancelExposure(article);
          }
          if (isX) return;
        }
        if (!active || !el.isConnected || !visible.has(el) || el.closest(ignored)) return;
        if(el.checkVisibility && !el.checkVisibility({checkOpacity:true,checkVisibilityCSS:true}))return;
        let text = textOf(el);
        const img = el.matches('img') ? el : el.querySelector('img');
        if (img && !img.closest(sensitive)) text=clean(text+' '+clean(img.alt,300));
        if (text.length < 12 && !img) return;
        let url = local ? location.href : safeURL(location.href);
        if (!local && el.matches('article,[role="article"],li')) {
          const timeLink = el.querySelector('time')?.closest('a[href]');
          const permalink = timeLink || el.querySelector('a[rel~="bookmark"],a[itemprop="url"]');
          if (permalink) url=safeURL(permalink.href) || url;
        }
        if (!url) return;
        const fingerprint=url+'\n'+text+'\n'+(img?.currentSrc || '');
        if (fingerprints.get(el)===fingerprint) return;
        fingerprints.set(el,fingerprint);
        const record={url,title:clean(document.title,240),text,appearance:styling ? appearance(el) : '', image:null};
        pending.set(fingerprint,{record,el,img,src:img?.currentSrc});
        while(pending.size>16) pending.delete(pending.keys().next().value);
        schedule();
      }
      function schedule() {
        if (!timer && active && pending.size) timer=setTimeout(flush,Math.max(250,1000-(performance.now()-lastSend)));
      }
      function avatarLayer(img,hit) {
        if (!isX || !hit || !img || !img.currentSrc.startsWith('https://pbs.twimg.com/profile_images/')) return false;
        const link=img.closest('a'), layer=img.parentElement?.querySelector('div[style*="background-image"]');
        if (!link || !layer || !link.contains(hit) || link.offsetWidth>90 || !getComputedStyle(layer).backgroundImage.includes(img.currentSrc)) return false;
        const a=layer.getBoundingClientRect(), b=img.getBoundingClientRect();
        return ['x','y','width','height'].every(k=>Math.abs(a[k]-b[k])<1);
      }
      function flush() {
        timer=null; if(!active) return;
        const now=performance.now(), batch=[];
        for (const [key,item] of pending) {
          if(batch.length===4) break;
          pending.delete(key);
          const {record,el,img,src}=item;
          // Text is already copied: recycling/removal cannot erase a seen post.
          if(el.isConnected && visible.has(el)) {
            if(!record.post) record.appearance=appearance(el);
            const postVisible = record.post && identity(el)?.url === record.url && exposed(el);
            if(images && img?.isConnected && img.currentSrc===src && (record.post ? postVisible && now-lastScroll>150 : now-lastScroll>400 && now-lastImage>8000) && !img.closest(sensitive)) {
              const r=img.getBoundingClientRect();
              if(r.width>=(record.post?24:100) && r.height>=(record.post?24:80) && r.width*r.height<innerWidth*innerHeight*.85 && r.top>=0 && r.left>=0 && r.bottom<=innerHeight && r.right<=innerWidth) {
                // Avoid capturing an editable overlay above an image.
                const points=[[.1,.1],[.5,.5],[.9,.9]];
                const fields=document.querySelectorAll(sensitive);
                const clear=fields.length<64 && !Array.from(fields).some(n=>{
                  const f=n.getBoundingClientRect();return f.width>0 && f.height>0 && f.left<r.right && f.right>r.left && f.top<r.bottom && f.bottom>r.top;
                }) && points.every(([x,y])=>{
                  const hit=document.elementFromPoint(r.x+r.width*x,r.y+r.height*y);
                  return hit===img || (postVisible && avatarLayer(img,hit));
                });
                if(clear) { record.image={x:r.x,y:r.y,width:r.width,height:r.height,src}; lastImage=now; }
              }
            }
          }
          batch.push(record);
        }
        if(batch.length) {
          lastSend=now;
          try { webkit.messageHandlers.bowserHistory.postMessage({token,url:location.href,records:batch}); } catch {}
        }
        for(const el of observed) if(!el.isConnected) { observed.delete(el);visible.delete(el);observer.unobserve(el); }
        schedule();
      }
      function enqueue(root) {
        if(root?.nodeType!==1 || root.closest(ignored)) return;
        if(scans.length<24) scans.push({root,walker:document.createTreeWalker(root,NodeFilter.SHOW_ELEMENT),first:true});
        if(!scanTimer && active) scanTimer=setTimeout(scan,100);
      }
      function scan() {
        scanTimer=null; if(!active) return;
        let count=0;
        while(scans.length && count++<100) {
          const task=scans[0], el=task.first ? task.root : task.walker.nextNode(); task.first=false;
          if(!el) { scans.shift();continue; }
          if(isX && !el.matches('article[data-testid="tweet"]')) continue;
          if(observed.size>=maxObserved) {
            const old=Array.from(observed).find(n=>!visible.has(n));
            if(old) { observed.delete(old);observer.unobserve(old); } else { scans=[];break; }
          }
          if(el.matches(candidates) && !el.closest(ignored) && !el.parentElement?.closest('article,[role="article"]')) {
            if(!observed.has(el)) { observed.add(el);observer.observe(el); }
          }
        }
        if(scans.length) scanTimer=setTimeout(scan,100);
      }
      function visitViewport() {
        settleTimer=null; if(!active) return;
        if(performance.now()-lastScroll<400) { settleTimer=setTimeout(visitViewport,750);return; }
        // Recover visible blocks beyond the bounded observer set on long pages.
        // This runs once after scrolling settles, never for every scroll event.
        for(const x of [.2,.5,.8]) for(const y of [.15,.4,.65,.9]) {
          const hit=document.elementFromPoint(innerWidth*x,innerHeight*y);
          const el=hit?.closest('article,[role="article"]') || hit?.closest(candidates);
          if(el && !el.closest(ignored)) {
            if(!observed.has(el)) {
              if(observed.size>=maxObserved) {
                const old=Array.from(observed).find(n=>!visible.has(n));
                if(!old)continue;observed.delete(old);observer.unobserve(old);
              }
              observed.add(el);observer.observe(el);
            }
            visible.add(el);capture(el);
          }
        }
      }
      const onScroll=()=>{lastScroll=performance.now();if(!settleTimer)settleTimer=setTimeout(visitViewport,750);};
      function drainDirty() {
        dirtyTimer=null;if(!active)return;
        for(const el of Array.from(dirty).slice(0,4)) { dirty.delete(el);capture(el); }
        if(dirty.size)dirtyTimer=setTimeout(drainDirty,250);
      }
      function stop() {
        active=false; observer?.disconnect();mutations?.disconnect();
        clearTimeout(timer);clearTimeout(scanTimer);clearTimeout(settleTimer);clearTimeout(dirtyTimer);timer=scanTimer=settleTimer=dirtyTimer=null;
        for(const el of exposures.keys())cancelExposure(el);
        recent.clear();
        dirty.clear();
        observed.clear();visible.clear();pending.clear();scans=[];
        removeEventListener('scroll',onScroll,true);
      }
      globalThis.__bowserHistory={stop,avatarLayer,setImages(value) { images=value && !local; },start(nextToken,includeImages,allowRecall=true) {
        recall = allowRecall;
        if(active && token===nextToken) { images=includeImages && !local;return; }
        stop();if((mail||isX) && !recall)return;active=true;token=nextToken;images=includeImages && !local;fingerprints=new WeakMap();
        observer=new IntersectionObserver(entries=>{
          for(const e of entries) {
            if(e.isIntersecting && (e.intersectionRatio>=.3 || (e.target.matches('article,[role="article"]') && e.intersectionRect.height>=innerHeight*.4))) { visible.add(e.target);capture(e.target); }
            else { visible.delete(e.target);cancelExposure(e.target); }
          }
        },{threshold:[0,.3,.4,.6]});
        mutations=new MutationObserver(records=>{
          let count=0;
          for(const m of records) {
            if(count++>=48) break;
            const el=m.target.nodeType===1 ? m.target : m.target.parentElement;
            const block=el?.closest('article,[role="article"]') || el?.closest(candidates);
            if(block && visible.has(block) && dirty.size<16) dirty.add(block);
            for(const n of Array.from(m.addedNodes).slice(0,12)) enqueue(n);
          }
          if(dirty.size && !dirtyTimer)dirtyTimer=setTimeout(drainDirty,250);
        });
        if(document.body) { enqueue(document.body);mutations.observe(document.body,{subtree:true,childList:true,characterData:true,attributes:true,attributeFilter:['src','alt','href','datetime','data-legacy-thread-id']}); }
        addEventListener('scroll',onScroll,{passive:true,capture:true});
        settleTimer=setTimeout(visitViewport,750);
      }};
    })();
    """#

    static let validateImage = #"""
    const hit=document.elementFromPoint(rect.x+rect.width/2,rect.y+rect.height/2);
    const img=hit?.tagName==='IMG' ? hit : hit?.closest('a')?.querySelector('img');
    if(img!==hit && !globalThis.__bowserHistory?.avatarLayer(img,hit))return false;
    if(!img || img.tagName!=='IMG' || img.currentSrc!==src)return false;
    const r=img.getBoundingClientRect();
    if(['x','y','width','height'].some(k=>Math.abs(r[k]-rect[k])>1))return false;
    const fields=document.querySelectorAll('input,textarea,select,[contenteditable]:not([contenteditable="false"]),[role="textbox"],[data-private],[data-sensitive]');
    if(fields.length>64)return false;
    return !Array.from(fields).some(n=>{
      const f=n.getBoundingClientRect();return f.width>0&&f.height>0&&f.left<r.right&&f.right>r.left&&f.top<r.bottom&&f.bottom>r.top;
    });
    """#
}
