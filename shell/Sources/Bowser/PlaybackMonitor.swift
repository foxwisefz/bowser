/// Runs in WebKit's isolated client world. No URLs, media positions, pixels,
/// page strings or playback commands cross the bridge.
enum PlaybackMonitor {
    static let script = #"""
    (() => {
      let states = new WeakMap();
      const pipVideos = new WeakSet();
      const send = (kind, q) => window.webkit.messageHandlers.bowserPlayback.postMessage({
        kind, total: q.totalVideoFrames, dropped: q.droppedVideoFrames
      });
      const visible = v => {
        if (!v.isConnected) return false;
        if (pipVideos.has(v)) return true;
        if (document.visibilityState !== 'visible') return false;
        const r = v.getBoundingClientRect();
        return r.width > 0 && r.height > 0 && r.right > 0 && r.bottom > 0 &&
          r.left < innerWidth && r.top < innerHeight &&
          (v.checkVisibility?.({opacityProperty:true,visibilityProperty:true}) ?? true);
      };
      function observe(e) {
        const v = e.target;
        if (!(v instanceof HTMLVideoElement) || !v.getVideoPlaybackQuality) return;
        // WebKit can report both native and standard transitions. Reconcile
        // actual mode on media events too, including already-running players.
        const pip = document.pictureInPictureElement === v || v.webkitPresentationMode === 'picture-in-picture';
        if (pip !== pipVideos.has(v)) {
          if (pip) pipVideos.add(v); else pipVideos.delete(v);
          states.delete(v);
          send(pip ? 'pipEnter' : 'pipExit',v.getVideoPlaybackQuality());
        }
        if (['enterpictureinpicture','leavepictureinpicture','webkitpresentationmodechanged'].includes(e.type)) return;
        const now = performance.now(), state = states.get(v);
        if (e.type !== 'timeupdate') {
          states.delete(v);
          if (e.type === 'error') {
            if (v.error?.code === 3 && visible(v)) send(pip ? 'pipDecodeError' : 'decodeError',v.getVideoPlaybackQuality());
          } else if (['playing','pause','ended'].includes(e.type)) {
            const q = v.getVideoPlaybackQuality();
            send(e.type,q);
            if (e.type === 'playing' && visible(v) && v.readyState >= 3 && v.videoWidth && v.videoHeight)
              states.set(v,{checked:now,start:now,time:v.currentTime,q,reported:now});
          }
          return;
        }
        if (v.paused || v.ended || v.seeking || v.readyState < 3 || !v.videoWidth || !v.videoHeight ||
            v.playbackRate <= 0 || v.playbackRate > 2 || v.srcObject) {
          states.delete(v); return;
        }
        if (state && now - state.checked < 1000) return;
        if (!visible(v)) { states.delete(v); return; }
        const q = v.getVideoPlaybackQuality();
        const fresh = () => ({checked:now, start:now, time:v.currentTime, q, reported:now});
        if (!state || now - state.checked > 3000) {
          states.set(v,fresh()); send(pip ? 'pipQuality' : 'quality',q); return;
        }
        state.checked = now;
        const frames = q.totalVideoFrames - state.q.totalVideoFrames;
        const drops = q.droppedVideoFrames - state.q.droppedVideoFrames;
        if (now - state.reported >= 15000) { send(pip ? 'pipQuality' : 'quality',q); state.reported = now; }
        if (frames < 0 || drops !== frames || v.currentTime < state.time) {
          states.set(v,{...fresh(),reported:state.reported});
        } else if (!state.failed && frames >= 3 && now - state.start >= 5000 &&
                   v.currentTime - state.time >= 3) {
          state.failed = true;
          send(pip ? 'pipAllDropped' : 'allDropped',q);
        }
      }
      for (const name of ['enterpictureinpicture','leavepictureinpicture','webkitpresentationmodechanged',
                          'playing','pause','ended','timeupdate','error','seeking','waiting','emptied','loadstart','ratechange'])
        document.addEventListener(name,observe,true);
      document.addEventListener('visibilitychange',()=>{ states = new WeakMap(); });
    })();
    """#
}
