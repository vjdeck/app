import Foundation

/// JavaScript injected into each embedded Chromium (CEF) tab.
/// Mirrors the active `<video>` (or `<canvas>`) directly onto a full-bleed WebGL2
/// `<canvas>` inside a hidden same-process OSR popup (`__vjdeck_mirror`).
/// CEF intercepts `__vjdeck_mirror` as a windowless shared-texture browser and
/// delivers native-resolution zero-copy `IOSurfaceRef` frames via `OnAcceleratedPaint`
/// without any webpage UI or ScreenCaptureKit.
enum WebBrowserVideoTrackerScript {
    static let messageHandlerName = "vjdeckVideoTracker"

    static let source: String = #"""
    (function() {
      if (window.__vjdeckMirrorInstalled) return;
      window.__vjdeckMirrorInstalled = true;

      const MIRROR_ID = '__vjdeck_gpu_mirror';
      const MAX_W = 3840;
      const MAX_H = 2160;

      let sourceMode = 'video'; // 'video' | 'canvas'
      let pinnedElement = null;
      let canvasTarget = null; // canvas the per-frame loop blits; re-picked by report()
      let activeVideo = null;
      let activeVideoCallbackId = null;
      // Size and time of the active video's last decodable frame, so it can stay the source
      // while it seeks or reloads (see isHoldingFrame).
      let activeFrameWidth = 0;
      let activeFrameHeight = 0;
      let activeLastReadyAt = 0;
      // Timing last reported for the active video while it had a frame, reported again while a
      // held reload has no metadata, so the playback bar does not blink to LIVE / 0:00.
      let activeTiming = null;
      // Bumped whenever the active video's frame-callback chain is (re)armed; older chains stop.
      let frameCallbackToken = 0;
      let rafId = null;
      let forceMuteState = null;
      let loopOverride = true;
      // Tracks when each <video> most recently entered playback so a newly started foreground
      // audible player can take over from an older unpinned audible corner player.
      const seenPlaying = new WeakSet();
      const playStartedOrder = new WeakMap();
      let nextPlayOrder = 0;
      function notePlayStarted(v) {
        if (!v || v.tagName !== 'VIDEO') return;
        seenPlaying.add(v);
        playStartedOrder.set(v, ++nextPlayOrder);
      }
      // Deck playback range, normalized to the active video's duration (null: whole video).
      let rangeStart = null;
      let rangeEnd = null;
      let lastSignature = '';
      let lastCORSBlocked = false;

      const PREVIEW_ATLAS_ID = '__vjdeck_gpu_preview_atlas';
      const ATLAS_TILE_W = 264;
      const ATLAS_TILE_H = 148;
      const MAX_SOURCE_SNAPSHOTS = 16;
      let nextSourceId = 1;
      const sourceIds = new WeakMap();

      function getSourceId(el) {
        let id = sourceIds.get(el);
        if (!id) {
          id = nextSourceId++;
          sourceIds.set(el, id);
        }
        return id;
      }

      let previewActive = false;
      let previewWin = null;
      let previewCanvas = null;
      let previewGL = null;
      let previewProgram = null;
      let previewTexture = null;
      let previewMaxTexSize = 4096;
      let previewRafId = null;
      let previewLastDrawAt = 0;
      let previewLastSignature = '';
      // Preserves card order while the hover picker stays open so pausing/playing a video never
      // shuffles tiles under the cursor or desynchronizes card IDs from atlas paints.
      let previewOrderIds = [];

      function resetPreviewAtlasGL() {
        if (previewCanvas && previewCanvas.parentNode) {
          try { previewCanvas.parentNode.removeChild(previewCanvas); } catch (_) {}
        }
        previewCanvas = null;
        previewGL = null;
        previewProgram = null;
        previewTexture = null;
      }

      function closePreviewAtlasWindow() {
        previewActive = false;
        if (previewRafId !== null && window.cancelAnimationFrame) {
          try { window.cancelAnimationFrame(previewRafId); } catch (_) {}
        }
        previewRafId = null;
        previewLastSignature = '';
        previewOrderIds = [];
        resetPreviewAtlasGL();
        if (previewWin && !previewWin.closed) {
          try { previewWin.close(); } catch (_) {}
        }
        previewWin = null;
      }

      let mirrorWin = null;
      let mirrorCanvas = null;
      let gl = null;
      let program = null;
      let texture = null;

      function resetMirrorGL() {
        if (mirrorCanvas && mirrorCanvas.parentNode) {
          try { mirrorCanvas.parentNode.removeChild(mirrorCanvas); } catch (_) {}
        }
        mirrorCanvas = null;
        gl = null;
        program = null;
        texture = null;
      }

      function closeMirrorWindow() {
        closePreviewAtlasWindow();
        resetMirrorGL();
        if (mirrorWin && !mirrorWin.closed) {
          try { mirrorWin.close(); } catch (_) {}
        }
        mirrorWin = null;
      }

      window.addEventListener('pagehide', closeMirrorWindow);
      window.addEventListener('beforeunload', closeMirrorWindow);

      function ensureMirrorGL() {
        if (gl && gl.isContextLost && gl.isContextLost()) {
          resetMirrorGL();
        }
        if (mirrorWin && mirrorWin.closed) {
          mirrorWin = null;
          resetMirrorGL();
        }
        if (!mirrorWin) {
          try {
            mirrorWin = window.open('about:blank', '__vjdeck_mirror');
          } catch (_) {
            mirrorWin = null;
          }
          if (!mirrorWin || !mirrorWin.document) {
            mirrorWin = null;
            return false;
          }
          try {
            const mdoc = mirrorWin.document;
            mdoc.documentElement.style.cssText = 'margin:0;padding:0;width:100%;height:100%;overflow:hidden;background:#000;';
            mdoc.body.style.cssText = 'margin:0;padding:0;width:100%;height:100%;overflow:hidden;background:#000;';
          } catch (_) {}
        }
        if (!mirrorCanvas) {
          const mdoc = mirrorWin.document;
          mirrorCanvas = mdoc.createElement('canvas');
          mirrorCanvas.id = MIRROR_ID;
          mirrorCanvas.width = 2;
          mirrorCanvas.height = 2;
          mirrorCanvas.style.cssText = 'position:fixed;inset:0;width:100vw;height:100vh;display:block;';
          mirrorCanvas.addEventListener('webglcontextlost', (e) => {
            e.preventDefault();
            gl = null;
            program = null;
            texture = null;
          }, false);
          mdoc.body.appendChild(mirrorCanvas);
        }
        if (gl) return true;

        gl = mirrorCanvas.getContext('webgl2', {
          alpha: false,
          antialias: false,
          depth: false,
          stencil: false,
          preserveDrawingBuffer: false,
          powerPreference: 'high-performance'
        });
        if (!gl) return false;

        const vs = gl.createShader(gl.VERTEX_SHADER);
        gl.shaderSource(vs, `#version 300 es
          out vec2 uv;
          void main() {
            vec2 p = vec2((gl_VertexID & 1) * 2 - 1, (gl_VertexID >> 1) * 2 - 1);
            uv = vec2(p.x * 0.5 + 0.5, 1.0 - (p.y * 0.5 + 0.5));
            gl_Position = vec4(p, 0.0, 1.0);
          }`);
        gl.compileShader(vs);

        const fs = gl.createShader(gl.FRAGMENT_SHADER);
        gl.shaderSource(fs, `#version 300 es
          precision mediump float;
          uniform sampler2D uTex;
          in vec2 uv;
          out vec4 col;
          void main() {
            col = texture(uTex, uv);
          }`);
        gl.compileShader(fs);

        program = gl.createProgram();
        gl.attachShader(program, vs);
        gl.attachShader(program, fs);
        gl.linkProgram(program);

        texture = gl.createTexture();
        gl.bindTexture(gl.TEXTURE_2D, texture);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
        return true;
      }

      function collectElements(root, tagName, out) {
        if (!root) return;
        let nodes;
        try {
          nodes = root.querySelectorAll(tagName + ', iframe');
        } catch (_) {
          return;
        }
        for (const el of nodes) {
          if (el.tagName === tagName) {
            if (el.id !== MIRROR_ID && el.id !== PREVIEW_ATLAS_ID) out.push(el);
          } else if (el.tagName === 'IFRAME') {
            try {
              if (el.contentDocument) collectElements(el.contentDocument, tagName, out);
            } catch (_) {}
          }
        }
        let all;
        try {
          all = root.querySelectorAll('*');
        } catch (_) {
          return;
        }
        for (const el of all) {
          if (el.shadowRoot) collectElements(el.shadowRoot, tagName, out);
        }
      }

      // Walking the whole DOM (and every shadow root) is expensive on heavy pages, so element lists are
      // cached. They refresh after light-DOM changes (at most every 400 ms), every 1.5 s regardless
      // (shadow-root changes are not observed), or as soon as a cached element is detached.
      const CANDIDATE_REFRESH_MIN_MS = 400;
      const CANDIDATE_REFRESH_MAX_MS = 1500;
      const candidateCache = {};
      let domGeneration = 0;
      try {
        new MutationObserver(() => { domGeneration++; })
          .observe(document, { childList: true, subtree: true });
      } catch (_) {}

      function invalidateCandidateCache() {
        for (const key of Object.keys(candidateCache)) delete candidateCache[key];
      }

      function collectCached(tagName) {
        const now = performance.now();
        const cached = candidateCache[tagName];
        if (cached) {
          const age = now - cached.time;
          const stale = age >= CANDIDATE_REFRESH_MAX_MS
            || (cached.generation !== domGeneration && age >= CANDIDATE_REFRESH_MIN_MS)
            || cached.elements.some(el => !el.isConnected);
          if (!stale) return cached.elements;
        }
        const elements = [];
        collectElements(document, tagName, elements);
        candidateCache[tagName] = { elements, time: now, generation: domGeneration };
        return elements;
      }

      function hasDecodableFrame(v) {
        return v.readyState >= 2 && v.videoWidth >= 16 && v.videoHeight >= 16;
      }

      // A video without a current frame is normally skipped. The mirrored video drops to that
      // state while it seeks into an unbuffered range or reloads its source; skipping it then
      // would switch the mirror to another video's still frame, or to black when it is the only
      // video. Instead it stays the source and the mirror holds its last frame until a new one
      // decodes. A source that is not actively fetching (emptied, or suspended at metadata, e.g.
      // a paused video given new media) is held only briefly, for players that clear src before
      // setting the next one; otherwise another playing video could never take over.
      const HOLD_IDLE_SOURCE_MS = 3000;
      function isHoldingFrame(v) {
        if (v !== activeVideo || !v.isConnected || activeFrameWidth < 16 || activeFrameHeight < 16) return false;
        if (v.seeking) return true;
        const loading = !!v.currentSrc && !v.error && v.networkState === HTMLMediaElement.NETWORK_LOADING;
        return loading || performance.now() - activeLastReadyAt < HOLD_IDLE_SOURCE_MS;
      }

      function noteActiveFrameReady(v) {
        activeFrameWidth = v.videoWidth;
        activeFrameHeight = v.videoHeight;
        activeLastReadyAt = performance.now();
      }

      // Whether the page itself treats this video as audible (as opposed to a muted autoplay
      // hero banner or hover preview). Tab-level mute is enforced by CEF outside the DOM, so
      // `v.muted` always reflects the page's own mute state.
      function isAudibleCandidate(v) {
        if (typeof v.volume === 'number' && v.volume <= 0) return false;
        return !v.muted;
      }

      function isInPictureInPicture(v) {
        if (!v) return false;
        const root = (typeof v.getRootNode === 'function') ? v.getRootNode() : v.ownerDocument;
        return !!(root && root.pictureInPictureElement === v);
      }

      function isVisibleVideo(v, layoutArea) {
        if (layoutArea <= 0) return false;
        try {
          const win = (v.ownerDocument && v.ownerDocument.defaultView) || window;
          if (win && typeof win.getComputedStyle === 'function') {
            const style = win.getComputedStyle(v);
            if (style) {
              if (style.display === 'none' || style.visibility === 'hidden' || style.visibility === 'collapse') {
                return false;
              }
              if (parseFloat(style.opacity) === 0) return false;
            }
          }
        } catch (_) {}
        return true;
      }

      function isAdElement(v) {
        try {
          if (!v || !v.closest) return false;
          if (v.closest('.ima-ad-container, .video-ads, [data-ad-playing="true"]')) return true;
          const ytPlayer = v.closest('.html5-video-player, #movie_player');
          if (ytPlayer) {
            if (ytPlayer.classList.contains('ad-showing') || ytPlayer.classList.contains('ad-interrupting')) {
              return true;
            }
            const scopedOverlay = ytPlayer.querySelector(
              '.ytp-ad-player-overlay, .ytp-ad-player-overlay-layout, .ytp-ad-skip-button-modern, .ytp-skip-ad-button'
            );
            return !!(scopedOverlay && (scopedOverlay.offsetWidth > 0 || scopedOverlay.offsetHeight > 0));
          }
        } catch (_) {}
        return false;
      }

      function getVideoCandidates() {
        const raw = collectCached('VIDEO');
        const candidates = [];
        for (const v of raw) {
          let vw = v.videoWidth || 0;
          let vh = v.videoHeight || 0;
          let holding = false;
          if (hasDecodableFrame(v)) {
            if (v === activeVideo) noteActiveFrameReady(v);
          } else if (isHoldingFrame(v)) {
            holding = true;
            if (vw < 16 || vh < 16) {
              vw = activeFrameWidth;
              vh = activeFrameHeight;
            }
          } else {
            continue;
          }
          const rect = v.getBoundingClientRect();
          const playing = !v.paused && !v.ended;
          if (playing) {
            if (!seenPlaying.has(v)) notePlayStarted(v);
          } else {
            seenPlaying.delete(v);
          }
          const audible = isAudibleCandidate(v);
          const inPiP = isInPictureInPicture(v);
          const isAd = isAdElement(v);
          const pixels = vw * vh;
          const layoutArea = Math.max(0, rect.width) * Math.max(0, rect.height);
          const visible = isVisibleVideo(v, layoutArea);
          const playOrder = playStartedOrder.get(v) || 0;
          candidates.push({ el: v, width: vw, height: vh, playing, audible, inPiP, visible, isAd, playOrder, pixels, layoutArea, holding });
        }
        candidates.sort((a, b) => {
          if (a.playing !== b.playing) return a.playing ? -1 : 1;
          if (a.inPiP !== b.inPiP) return a.inPiP ? -1 : 1;
          if (a.visible !== b.visible) return a.visible ? -1 : 1;
          if (a.audible !== b.audible) return a.audible ? -1 : 1;
          if (a.layoutArea !== b.layoutArea) return b.layoutArea - a.layoutArea;
          return b.pixels - a.pixels;
        });
        return candidates;
      }

      function getCanvasCandidates() {
        const raw = collectCached('CANVAS');
        const candidates = [];
        for (const c of raw) {
          const cw = c.width || 0;
          const ch = c.height || 0;
          if (cw < 64 || ch < 64) continue;
          const rect = c.getBoundingClientRect();
          if (rect.width < 32 || rect.height < 32) continue;
          candidates.push({
            el: c,
            width: cw,
            height: ch,
            playing: true,
            pixels: cw * ch,
            layoutArea: rect.width * rect.height
          });
        }
        candidates.sort((a, b) => b.layoutArea - a.layoutArea || b.pixels - a.pixels);
        return candidates;
      }

      // The pinned element if listed, else the active video while it is holding its last frame or
      // still playing (so shrinking into an in-page miniplayer/PiP never loses output to a larger
      // homepage banner or preview of equal/lower priority), else the best-ranked candidate.
      function preferredIndex(list) {
        if (pinnedElement) {
          const idx = list.findIndex(c => c.el === pinnedElement);
          if (idx >= 0) return idx;
        }
        if (activeVideo) {
          const idx = list.findIndex(c => c.el === activeVideo);
          if (idx >= 0) {
            const active = list[idx];
            const best = list[0];
            if (active.holding) return idx;
            const activeVisibleOrPiP = active.inPiP || active.visible;
            if (active.playing && activeVisibleOrPiP) {
              const bestOutranksTier =
                (best.inPiP && !active.inPiP) ||
                (best.playing && best.visible && best.audible && !active.audible) ||
                (best.playing && best.visible && best.audible && active.audible &&
                  best.el !== active.el && best.playOrder > active.playOrder);
              if (!bestOutranksTier) return idx;
            }
            // Pausing the active video (Deck Pause/CUE or in-page pause) must not hand output
            // over to a muted background autoplay video, even when the active video is site-muted
            // or at zero volume. Natural end (`ended`) and recognized ad breaks still hand over.
            if (active.el.paused && !active.el.ended && activeVisibleOrPiP) {
              if (!best.audible && !best.inPiP && !best.isAd) return idx;
            }
          }
        }
        return 0;
      }

      function pickCandidate() {
        const list = sourceMode === 'canvas' ? getCanvasCandidates() : getVideoCandidates();
        if (!list.length) {
          pinnedElement = null;
          return { candidate: null, count: 0, index: 0 };
        }
        if (pinnedElement && !list.some(c => c.el === pinnedElement)) {
          pinnedElement = null;
        }
        const idx = preferredIndex(list);
        return { candidate: list[idx], count: list.length, index: idx };
      }

      function clampedDimensions(w, h) {
        let outW = Math.min(MAX_W, Math.max(2, w | 0));
        let outH = Math.min(MAX_H, Math.max(2, h | 0));
        if (w > MAX_W || h > MAX_H) {
          const scale = Math.min(MAX_W / w, MAX_H / h);
          outW = Math.max(2, Math.round(w * scale));
          outH = Math.max(2, Math.round(h * scale));
        }
        return [outW, outH];
      }

      function blitElement(el, srcW, srcH) {
        if (!ensureMirrorGL()) return false;
        const [targetW, targetH] = clampedDimensions(srcW, srcH);
        const resized = mirrorCanvas.width !== targetW || mirrorCanvas.height !== targetH;
        if (resized) {
          mirrorCanvas.width = targetW;
          mirrorCanvas.height = targetH;
        }
        try {
          const drawW = gl.drawingBufferWidth || targetW;
          const drawH = gl.drawingBufferHeight || targetH;
          gl.viewport(0, 0, drawW, drawH);
          gl.useProgram(program);
          gl.bindTexture(gl.TEXTURE_2D, texture);
          gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, el);
          gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
          if (lastCORSBlocked || resized) {
            lastCORSBlocked = false;
            report(true);
          }
          return true;
        } catch (err) {
          const isSecurity = err && (err.name === 'SecurityError' || String(err).includes('SecurityError'));
          if (isSecurity && el.tagName === 'VIDEO') requestCORSUpgrade(el);
          if (isSecurity && !lastCORSBlocked) {
            lastCORSBlocked = true;
            report(true);
          }
          return false;
        }
      }

      // A cross-origin <video> loaded without `crossorigin` is opaque, so texImage2D above throws
      // SecurityError. VJDeck asks the native side to proxy that exact media URL with CORS headers
      // (most media CDNs omit them), and once it replies the element is reloaded with
      // crossOrigin="anonymous" at the same position and play state. Each URL is tried once per page.
      const corsRequestedURLs = new Set();
      const corsUpgradedVideos = new WeakMap(); // video -> media URL it was upgraded for
      // Tracks user/page pauses per media URL (ignoring pauses emitted by our own `v.load()`),
      // so a CORS reload triggered before `autoplay` starts at HAVE_ENOUGH_DATA does not cancel it.
      const explicitPausedURL = new WeakMap();
      const internalReloading = new WeakSet();

      function mediaURLWithoutHash(v) {
        const src = (v && v.currentSrc) || '';
        const hash = src.indexOf('#');
        return hash >= 0 ? src.slice(0, hash) : src;
      }

      function requestCORSUpgrade(v) {
        if (v.crossOrigin !== null || v.srcObject) return;
        const url = mediaURLWithoutHash(v);
        if (!/^https?:/i.test(url) || corsRequestedURLs.has(url)) return;
        corsRequestedURLs.add(url);
        try { console.debug('__VJDECK_CORS__:' + url); } catch (_) {}
      }

      // `state` carries the position and play state over from an earlier reload that failed.
      function reloadVideoKeepingState(v, crossOrigin, onFailure, state) {
        const time = state ? state.time : (Number.isFinite(v.currentTime) ? v.currentTime : 0);
        const neverPlayed = !v.played || v.played.length === 0;
        const pendingAutoplay = !!(
          v.autoplay && v.paused && !v.ended && time === 0 && neverPlayed
          && explicitPausedURL.get(v) !== mediaURLWithoutHash(v)
        );
        const wasPaused = state ? state.wasPaused : (v.paused && !pendingAutoplay);
        const rate = state ? state.rate : (Number(v.playbackRate) || 1.0);
        // With preload="none" a reloaded element fetches nothing and never reaches loadedmetadata,
        // so ask for metadata during the reload and give the page its own value back afterwards.
        const preloadAttr = v.getAttribute('preload');
        if (v.preload === 'none') v.preload = 'metadata';
        let settled = false;
        const cleanup = () => {
          v.removeEventListener('loadedmetadata', onReady);
          v.removeEventListener('error', onError, true);
          if (preloadAttr === null) {
            v.removeAttribute('preload');
          } else {
            v.setAttribute('preload', preloadAttr);
          }
        };
        const onReady = () => {
          if (settled) return;
          settled = true;
          cleanup();
          try { if (time > 0 && Number.isFinite(v.duration) && time < v.duration) v.currentTime = time; } catch (_) {}
          try { v.playbackRate = rate; } catch (_) {}
          if (wasPaused) {
            try { v.pause(); } catch (_) {}
          } else {
            const p = v.play();
            if (p && p.catch) p.catch(() => {});
          }
          if (activeVideo === v) {
            if (hasDecodableFrame(v)) {
              noteActiveFrameReady(v);
              blitElement(v, v.videoWidth, v.videoHeight);
            }
            armVideoFrameCallback(v);
          }
          report(true);
        };
        const fail = () => {
          if (settled) return;
          settled = true;
          cleanup();
          if (onFailure) onFailure({ wasPaused, time, rate });
        };
        // Capture phase also sees errors fired at <source> children, which do not bubble. Those fire
        // for every candidate the element skips, so only the last one failing (no source left) counts.
        const onError = (e) => {
          if (settled) return;
          if (e.target === v) {
            fail();
          } else if (e.target && e.target.tagName === 'SOURCE' && e.target.parentNode === v) {
            setTimeout(() => {
              if (v.networkState === HTMLMediaElement.NETWORK_NO_SOURCE && v.readyState === 0) fail();
            }, 0);
          }
        };
        v.addEventListener('loadedmetadata', onReady);
        v.addEventListener('error', onError, true);
        if (crossOrigin) {
          v.crossOrigin = crossOrigin;
        } else {
          v.removeAttribute('crossorigin');
        }
        internalReloading.add(v);
        try { v.load(); } finally { internalReloading.delete(v); }
        // load() pauses the element; resume now so playback (and loading) does not wait for metadata.
        if (!wasPaused) {
          const p = v.play();
          if (p && p.catch) p.catch(() => {});
        }
      }

      // The proxy must drop a URL before its element goes back to no-cors, or that reload would be
      // proxied too (without cookies) and fail the same way.
      const pendingRevokes = new Map(); // url -> callbacks waiting for the proxy to drop it
      function afterCORSRevoke(url, fn) {
        let waiting = pendingRevokes.get(url);
        if (!waiting) {
          waiting = [];
          pendingRevokes.set(url, waiting);
          try { console.debug('__VJDECK_CORS_REVOKE__:' + url); } catch (_) {}
          // Go ahead anyway if no reply comes (the tab is closing).
          setTimeout(() => window.__vjdeckCorsRevoked(url), 2000);
        }
        waiting.push(fn);
      }

      window.__vjdeckCorsRevoked = function(url) {
        const waiting = pendingRevokes.get(url);
        if (!waiting) return;
        pendingRevokes.delete(url);
        for (const fn of waiting) {
          try { fn(); } catch (_) {}
        }
      };

      window.__vjdeckCorsUpgradeReady = function(url) {
        const videos = [];
        collectElements(document, 'VIDEO', videos);
        for (const v of videos) {
          if (v.crossOrigin !== null || v.srcObject || mediaURLWithoutHash(v) !== url) continue;
          corsUpgradedVideos.set(v, url);
          reloadVideoKeepingState(v, 'anonymous', (state) => {
            // The proxied CORS load failed (e.g. the media needs cookies): restore the original
            // no-cors element so the page keeps playing; the Deck stays "CORS blocked".
            corsUpgradedVideos.delete(v);
            afterCORSRevoke(url, () => reloadVideoKeepingState(v, null, null, state));
          });
        }
      };

      // A page that later points an upgraded element at other media (SPA navigation) would load the
      // new URL in CORS mode without the proxy and fail. Put such an element back in no-cors mode;
      // if the new media is cross-origin too, the next blit requests an upgrade for it.
      // Checked on `error` as well, in case currentSrc was not updated yet when `loadstart` fired.
      const releaseRetargetedUpgrade = (e) => {
        const v = e.target;
        if (!v || v.tagName !== 'VIDEO' || !corsUpgradedVideos.has(v)) return;
        if (mediaURLWithoutHash(v) === corsUpgradedVideos.get(v)) return;
        corsUpgradedVideos.delete(v);
        explicitPausedURL.delete(v);
        if (v.crossOrigin === 'anonymous') {
          const shouldResume = !v.paused || !!v.autoplay;
          v.removeAttribute('crossorigin');
          internalReloading.add(v);
          try { v.load(); } finally { internalReloading.delete(v); }
          if (shouldResume) {
            const p = v.play();
            if (p && p.catch) p.catch(() => {});
          }
        }
      };
      document.addEventListener('loadstart', releaseRetargetedUpgrade, true);
      document.addEventListener('error', releaseRetargetedUpgrade, true);

      function detachVideoCallback() {
        if (activeVideo && activeVideoCallbackId !== null && activeVideo.cancelVideoFrameCallback) {
          try { activeVideo.cancelVideoFrameCallback(activeVideoCallbackId); } catch (_) {}
        }
        activeVideo = null;
        activeVideoCallbackId = null;
      }

      function attachVideoCallback(v) {
        if (activeVideo === v) return;
        detachVideoCallback();
        activeVideo = v;
        lastCORSBlocked = false;
        activeFrameWidth = 0;
        activeFrameHeight = 0;
        activeTiming = null;

        if (hasDecodableFrame(v)) {
          noteActiveFrameReady(v);
          blitElement(v, v.videoWidth, v.videoHeight);
        }
        armVideoFrameCallback(v);
      }

      // (Re)starts the per-frame blit chain for the active video. Also called when the active
      // video loads new media while held (see isHoldingFrame): it is never detached then, and a
      // pending callback is not guaranteed to survive the media reload.
      function armVideoFrameCallback(v) {
        if (!v.requestVideoFrameCallback) return;
        if (activeVideoCallbackId !== null && v.cancelVideoFrameCallback) {
          try { v.cancelVideoFrameCallback(activeVideoCallbackId); } catch (_) {}
        }
        const token = ++frameCallbackToken;
        const onFrame = () => {
          if (activeVideo !== v || sourceMode !== 'video' || token !== frameCallbackToken) return;
          if (rangeStart !== null) enforcePlaybackRange(v, false);
          if (hasDecodableFrame(v)) {
            noteActiveFrameReady(v);
            blitElement(v, v.videoWidth, v.videoHeight);
          }
          activeVideoCallbackId = v.requestVideoFrameCallback(onFrame);
        };
        activeVideoCallbackId = v.requestVideoFrameCallback(onFrame);
      }

      function ensureCanvasLoop() {
        if (rafId !== null) return;
        const step = () => {
          rafId = null;
          if (sourceMode === 'canvas') {
            // Per-frame blits reuse report()'s pick instead of re-walking the DOM every frame.
            if (!canvasTarget || !canvasTarget.isConnected) {
              const picked = pickCandidate();
              canvasTarget = picked.candidate ? picked.candidate.el : null;
            }
            if (canvasTarget && canvasTarget.width > 0 && canvasTarget.height > 0) {
              blitElement(canvasTarget, canvasTarget.width, canvasTarget.height);
            }
            rafId = window.requestAnimationFrame(step);
          } else if (activeVideo && !activeVideo.requestVideoFrameCallback) {
            if (activeVideo.readyState >= 2 && activeVideo.videoWidth > 0 && activeVideo.videoHeight > 0) {
              blitElement(activeVideo, activeVideo.videoWidth, activeVideo.videoHeight);
            }
            rafId = window.requestAnimationFrame(step);
          }
        };
        rafId = window.requestAnimationFrame(step);
      }

      function isAdPlaying(v) {
        try {
          const doc = (v && v.ownerDocument) || document;
          const overlaySelector =
            '.ytp-ad-player-overlay, .ytp-ad-player-overlay-layout, .ytp-ad-skip-button-modern, .ytp-skip-ad-button';
          if (v && v.closest) {
            const ytPlayer = v.closest('.html5-video-player, #movie_player');
            if (ytPlayer) {
              if (ytPlayer.classList.contains('ad-showing') || ytPlayer.classList.contains('ad-interrupting')) {
                return true;
              }
              const scopedOverlay = ytPlayer.querySelector(overlaySelector);
              return !!(scopedOverlay && (scopedOverlay.offsetWidth > 0 || scopedOverlay.offsetHeight > 0));
            }
            if (v.closest('.ima-ad-container, .video-ads, [data-ad-playing="true"]')) {
              return true;
            }
          }
          if (doc.querySelector('.html5-video-player.ad-showing, .html5-video-player.ad-interrupting')) {
            return true;
          }
          const adOverlay = doc.querySelector(overlaySelector);
          if (adOverlay && (adOverlay.offsetWidth > 0 || adOverlay.offsetHeight > 0)) {
            return true;
          }
        } catch (_) {}
        return false;
      }

      function syncVideoLoop(v, knownAdPlaying) {
        if (!v) return;
        const adPlaying = (typeof knownAdPlaying === 'boolean') ? knownAdPlaying : isAdPlaying(v);
        const shouldLoop = !!(loopOverride && !adPlaying);
        if (shouldLoop && !v.loop) {
          try { v.loop = true; } catch (_) {}
        } else if (!shouldLoop && v.loop) {
          try { v.loop = false; } catch (_) {}
        }
      }

      // Audible state for the tab's speaker icon (CEF does not expose Chromium's). Counts media
      // elements seen playing (play events, play() calls, and a scan of what is already in the page,
      // since this script is injected at load end) and started WebAudio sources until they end.
      const seenMedia = new Set();
      const liveAudioSources = new Set();
      function noteMedia(el) {
        if (el instanceof HTMLMediaElement) seenMedia.add(el);
      }
      try { document.querySelectorAll('video, audio').forEach(noteMedia); } catch (_) {}
      document.addEventListener('play', (e) => noteMedia(e.target), true);
      try {
        const mediaProto = HTMLMediaElement.prototype;
        const nativePlay = mediaProto.play;
        mediaProto.play = function() {
          noteMedia(this);
          return nativePlay.apply(this, arguments);
        };
      } catch (_) {}
      // AudioBufferSourceNode declares its own start() (with offset/duration), shadowing the one on
      // AudioScheduledSourceNode that oscillators and constant sources use, so wrap both.
      function wrapSourceStart(proto) {
        if (!proto || !Object.prototype.hasOwnProperty.call(proto, 'start')) return;
        const nativeStart = proto.start;
        proto.start = function() {
          const result = nativeStart.apply(this, arguments);
          const node = this;
          if (!liveAudioSources.has(node)) {
            liveAudioSources.add(node);
            node.addEventListener('ended', () => liveAudioSources.delete(node), { once: true });
          }
          return result;
        };
      }
      try { wrapSourceStart(window.AudioScheduledSourceNode && AudioScheduledSourceNode.prototype); } catch (_) {}
      try { wrapSourceStart(window.AudioBufferSourceNode && AudioBufferSourceNode.prototype); } catch (_) {}

      // A video without an audio track (silent loops, previews) never counts. Chromium exposes
      // decoded audio bytes; other engines expose audio tracks.
      function hasAudio(m) {
        if (m.tagName !== 'VIDEO') return true;
        if (typeof m.webkitAudioDecodedByteCount === 'number') return m.webkitAudioDecodedByteCount > 0;
        if (m.audioTracks) return m.audioTracks.length > 0;
        return true;
      }

      // Playing with sound on the page itself, ignoring CEF's tab-level mute.
      function mediaHasSound(m) {
        return !m.paused && !m.ended && !m.muted && m.volume > 0 && hasAudio(m);
      }

      // `audible`: sound is playing now. `audibleIfUnmuted`: sound would play if CEF's tab-level
      // mute were lifted, so unmuting can show the speaker right away without counting muted banners.
      function audioState() {
        let audibleIfUnmuted = false;
        const media = activeVideo ? [...seenMedia, activeVideo] : seenMedia;
        for (const m of media) {
          if (mediaHasSound(m)) {
            audibleIfUnmuted = true;
          } else if (!m.isConnected && (m.paused || m.ended)) {
            seenMedia.delete(m);
          }
        }
        for (const node of liveAudioSources) {
          const state = node.context ? node.context.state : 'closed';
          if (state === 'running') {
            audibleIfUnmuted = true;
          } else if (state === 'closed') {
            liveAudioSources.delete(node);
          }
        }
        return { audible: forceMuteState !== true && audibleIfUnmuted, audibleIfUnmuted };
      }

      // Whether the user is typing into the page, so VJDeck's keyboard mappings let the keys
      // through. Follows focus into shadow roots and same-origin frames; a cross-origin frame
      // cannot be inspected and counts as not typing.
      const nonTextInputTypes = new Set([
        'button', 'checkbox', 'color', 'file', 'hidden', 'image', 'radio', 'range', 'reset', 'submit'
      ]);
      function isTextEntryElement(el) {
        if (!el || el.disabled) return false;
        if (el.isContentEditable) return true;
        const tag = el.tagName;
        if (tag === 'TEXTAREA') return !el.readOnly;
        if (tag === 'SELECT') return true;
        if (tag === 'INPUT') {
          return !el.readOnly && !nonTextInputTypes.has(String(el.type || 'text').toLowerCase());
        }
        const role = el.getAttribute ? el.getAttribute('role') : null;
        return role === 'textbox' || role === 'searchbox' || role === 'combobox';
      }
      function isEditingText() {
        if (!document.hasFocus()) return false;
        let el = document.activeElement;
        for (let depth = 0; el && depth < 16; depth++) {
          if (el.shadowRoot && el.shadowRoot.activeElement) {
            el = el.shadowRoot.activeElement;
          } else if (el.tagName === 'IFRAME' || el.tagName === 'FRAME') {
            let inner = null;
            try { inner = el.contentDocument && el.contentDocument.activeElement; } catch (_) {}
            if (!inner) return false;
            el = inner;
          } else {
            break;
          }
        }
        return isTextEntryElement(el);
      }

      function report(force) {
        const picked = pickCandidate();
        let payload;
        canvasTarget = (picked.candidate && sourceMode === 'canvas') ? picked.candidate.el : null;
        if (!picked.candidate) {
          detachVideoCallback();
          lastCORSBlocked = false;
          payload = { found: false, mode: sourceMode, count: 0, corsBlocked: false };
        } else {
          const c = picked.candidate;
          const [targetW, targetH] = clampedDimensions(c.width, c.height);
          if (sourceMode === 'video') {
            const v = c.el;
            const adPlaying = isAdPlaying(v);
            syncVideoLoop(v, adPlaying);
            attachVideoCallback(v);
            if (!v.requestVideoFrameCallback) ensureCanvasLoop();
            const reportedW = (gl && gl.drawingBufferWidth > 2) ? gl.drawingBufferWidth : targetW;
            const reportedH = (gl && gl.drawingBufferHeight > 2) ? gl.drawingBufferHeight : targetH;
            let timing;
            if (c.holding && activeTiming && !(Number.isFinite(v.duration) && v.duration > 0)) {
              timing = activeTiming;
            } else {
              const dur = Number.isFinite(v.duration) && v.duration > 0 ? v.duration : 0;
              const isLive = !Number.isFinite(v.duration) || v.duration <= 0 || v.duration > 86400 * 7;
              timing = {
                currentTime: Number.isFinite(v.currentTime) && v.currentTime >= 0 ? Math.round(v.currentTime * 10) / 10 : 0,
                duration: isLive ? 0 : Math.round(dur * 10) / 10,
                isLive
              };
              if (!c.holding) activeTiming = timing;
            }
            payload = {
              found: true,
              mode: 'video',
              sourceWidth: reportedW,
              sourceHeight: reportedH,
              isPlaying: c.playing,
              isMuted: forceMuteState === true || !!v.muted || v.volume === 0,
              volume: typeof v.volume === 'number' ? Math.round(v.volume * 100) / 100 : 1.0,
              isLooping: !!loopOverride,
              playbackRate: Number(v.playbackRate) || 1.0,
              currentTime: timing.currentTime,
              duration: timing.duration,
              isLive: timing.isLive,
              isAdPlaying: adPlaying,
              count: picked.count,
              activeIndex: picked.index,
              activeSourceId: getSourceId(c.el),
              corsBlocked: lastCORSBlocked,
              mediaSrc: mediaURLWithoutHash(v)
            };
          } else {
            detachVideoCallback();
            ensureCanvasLoop();
            const reportedW = (gl && gl.drawingBufferWidth > 2) ? gl.drawingBufferWidth : targetW;
            const reportedH = (gl && gl.drawingBufferHeight > 2) ? gl.drawingBufferHeight : targetH;
            payload = {
              found: true,
              mode: 'canvas',
              sourceWidth: reportedW,
              sourceHeight: reportedH,
              isPlaying: true,
              isMuted: false,
              volume: 1.0,
              isLooping: false,
              playbackRate: 1.0,
              currentTime: 0,
              duration: 0,
              isLive: true,
              isAdPlaying: false,
              count: picked.count,
              activeIndex: picked.index,
              activeSourceId: getSourceId(c.el),
              corsBlocked: lastCORSBlocked,
              mediaSrc: ''
            };
          }
        }

        const audio = audioState();
        payload.audible = audio.audible;
        payload.audibleIfUnmuted = audio.audibleIfUnmuted;
        payload.editingText = isEditingText();
        const sig = JSON.stringify(payload);
        if (!force && sig === lastSignature) return;
        lastSignature = sig;
        try {
          console.debug('__VJDECK_MSG__:' + sig);
        } catch (_) {}
      }

      window.__vjdeckSetSourceMode = function(mode) {
        const next = (mode === 'canvas') ? 'canvas' : 'video';
        if (sourceMode !== next) {
          sourceMode = next;
          pinnedElement = null;
          lastCORSBlocked = false;
          detachVideoCallback();
        }
        report(true);
      };

      window.__vjdeckForceReport = function() {
        invalidateCandidateCache();
        const picked = pickCandidate();
        // A held video has no frame to upload; re-blitting it would replace the held frame.
        if (picked.candidate && !picked.candidate.holding) {
          blitElement(picked.candidate.el, picked.candidate.width, picked.candidate.height);
        }
        report(true);
      };

      window.__vjdeckSelectNextSource = function() {
        const list = sourceMode === 'canvas' ? getCanvasCandidates() : getVideoCandidates();
        if (list.length <= 1) return;
        const picked = pickCandidate();
        const nextIdx = (picked.index + 1) % list.length;
        pinnedElement = list[nextIdx].el;
        lastCORSBlocked = false;
        report(true);
      };

      function ensurePreviewAtlasGL() {
        if (previewGL && previewGL.isContextLost && previewGL.isContextLost()) {
          resetPreviewAtlasGL();
        }
        if (previewWin && previewWin.closed) {
          previewWin = null;
          resetPreviewAtlasGL();
        }
        if (!previewWin) {
          try {
            previewWin = window.open('about:blank', '__vjdeck_preview_atlas');
          } catch (_) {
            previewWin = null;
          }
          if (!previewWin || !previewWin.document) {
            previewWin = null;
            return false;
          }
          try {
            const pdoc = previewWin.document;
            pdoc.documentElement.style.cssText = 'margin:0;padding:0;width:100%;height:100%;overflow:hidden;background:#000;';
            pdoc.body.style.cssText = 'margin:0;padding:0;width:100%;height:100%;overflow:hidden;background:#000;';
          } catch (_) {}
        }
        if (!previewCanvas) {
          const pdoc = previewWin.document;
          previewCanvas = pdoc.createElement('canvas');
          previewCanvas.id = PREVIEW_ATLAS_ID;
          previewCanvas.width = ATLAS_TILE_W * 2;
          previewCanvas.height = ATLAS_TILE_H;
          previewCanvas.style.cssText = 'position:fixed;inset:0;width:100vw;height:100vh;display:block;';
          previewCanvas.addEventListener('webglcontextlost', (e) => {
            e.preventDefault();
            previewGL = null;
            previewProgram = null;
            previewTexture = null;
          }, false);
          pdoc.body.appendChild(previewCanvas);
        }
        if (previewGL) return true;

        previewGL = previewCanvas.getContext('webgl2', {
          alpha: false,
          antialias: false,
          depth: false,
          stencil: false,
          preserveDrawingBuffer: false,
          powerPreference: 'high-performance'
        });
        if (!previewGL) return false;

        const vs = previewGL.createShader(previewGL.VERTEX_SHADER);
        previewGL.shaderSource(vs, `#version 300 es
          out vec2 uv;
          void main() {
            vec2 p = vec2((gl_VertexID & 1) * 2 - 1, (gl_VertexID >> 1) * 2 - 1);
            uv = vec2(p.x * 0.5 + 0.5, 1.0 - (p.y * 0.5 + 0.5));
            gl_Position = vec4(p, 0.0, 1.0);
          }`);
        previewGL.compileShader(vs);
        if (previewGL.getShaderParameter && !previewGL.getShaderParameter(vs, previewGL.COMPILE_STATUS)) {
          resetPreviewAtlasGL();
          return false;
        }

        const fs = previewGL.createShader(previewGL.FRAGMENT_SHADER);
        previewGL.shaderSource(fs, `#version 300 es
          precision mediump float;
          uniform sampler2D uTex;
          in vec2 uv;
          out vec4 col;
          void main() {
            col = texture(uTex, uv);
          }`);
        previewGL.compileShader(fs);
        if (previewGL.getShaderParameter && !previewGL.getShaderParameter(fs, previewGL.COMPILE_STATUS)) {
          resetPreviewAtlasGL();
          return false;
        }

        previewProgram = previewGL.createProgram();
        previewGL.attachShader(previewProgram, vs);
        previewGL.attachShader(previewProgram, fs);
        previewGL.linkProgram(previewProgram);
        if (previewGL.getProgramParameter && !previewGL.getProgramParameter(previewProgram, previewGL.LINK_STATUS)) {
          resetPreviewAtlasGL();
          return false;
        }

        if (previewGL.getParameter && previewGL.MAX_TEXTURE_SIZE !== undefined) {
          const limit = previewGL.getParameter(previewGL.MAX_TEXTURE_SIZE);
          if (typeof limit === 'number' && limit >= 64) previewMaxTexSize = limit;
        }

        previewTexture = previewGL.createTexture();
        previewGL.bindTexture(previewGL.TEXTURE_2D, previewTexture);
        previewGL.texParameteri(previewGL.TEXTURE_2D, previewGL.TEXTURE_MIN_FILTER, previewGL.LINEAR);
        previewGL.texParameteri(previewGL.TEXTURE_2D, previewGL.TEXTURE_MAG_FILTER, previewGL.LINEAR);
        previewGL.texParameteri(previewGL.TEXTURE_2D, previewGL.TEXTURE_WRAP_S, previewGL.CLAMP_TO_EDGE);
        previewGL.texParameteri(previewGL.TEXTURE_2D, previewGL.TEXTURE_WRAP_T, previewGL.CLAMP_TO_EDGE);
        previewGL.pixelStorei(previewGL.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
        return true;
      }

      function previewAtlasGrid(count) {
        const n = Math.max(1, Math.min(count, MAX_SOURCE_SNAPSHOTS));
        let cols;
        if (n <= 4) cols = n;
        else if (n <= 6) cols = 3;
        else cols = 4;
        const rows = Math.max(1, Math.ceil(n / cols));
        return { cols, rows, count: Math.min(count, MAX_SOURCE_SNAPSHOTS) };
      }

      // Orders candidates stably across an open preview session and guarantees the active source is
      // never omitted when total candidates exceed MAX_SOURCE_SNAPSHOTS.
      function selectPreviewEntries(list, activeIdx) {
        const entries = list.map((candidate, rankIndex) => ({
          id: getSourceId(candidate.el),
          rankIndex,
          candidate,
          isActive: rankIndex === activeIdx
        }));
        let ordered;
        if (!previewOrderIds.length) {
          ordered = entries;
        } else {
          const byId = new Map(entries.map(e => [e.id, e]));
          ordered = [];
          for (const id of previewOrderIds) {
            const found = byId.get(id);
            if (found) {
              ordered.push(found);
              byId.delete(id);
            }
          }
          for (const remaining of byId.values()) ordered.push(remaining);
        }
        previewOrderIds = ordered.map(e => e.id);
        if (ordered.length <= MAX_SOURCE_SNAPSHOTS) return ordered;
        const capped = ordered.slice(0, MAX_SOURCE_SNAPSHOTS);
        const activeEntry = ordered.find(e => e.isActive);
        if (activeEntry && !capped.some(e => e.id === activeEntry.id)) {
          capped[MAX_SOURCE_SNAPSHOTS - 1] = activeEntry;
        }
        return capped;
      }

      function renderPreviewAtlasFrame(forceReport) {
        if (!previewActive) return;
        if (forceReport) invalidateCandidateCache();
        const list = sourceMode === 'canvas' ? getCanvasCandidates() : getVideoCandidates();
        const activeIdx = list.length ? preferredIndex(list) : 0;
        const selected = selectPreviewEntries(list, activeIdx);
        const grid = previewAtlasGrid(selected.length);
        const atlasW = grid.cols * ATLAS_TILE_W;
        const atlasH = grid.rows * ATLAS_TILE_H;
        const glReady = grid.count > 0 && ensurePreviewAtlasGL();
        if (glReady) {
          if (previewCanvas.width !== atlasW || previewCanvas.height !== atlasH) {
            previewCanvas.width = atlasW;
            previewCanvas.height = atlasH;
          }
          const drawBufW = previewGL.drawingBufferWidth || atlasW;
          const drawBufH = previewGL.drawingBufferHeight || atlasH;
          previewGL.viewport(0, 0, drawBufW, drawBufH);
          if (previewGL.clearColor && previewGL.clear) {
            previewGL.clearColor(0, 0, 0, 1);
            previewGL.clear(previewGL.COLOR_BUFFER_BIT);
          }
          previewGL.useProgram(previewProgram);
          previewGL.bindTexture(previewGL.TEXTURE_2D, previewTexture);
        }

        const items = [];
        for (let i = 0; i < grid.count; i++) {
          const entry = selected[i];
          const c = entry.candidate;
          const el = c.el;
          let hasFrame = false;
          let corsBlocked = false;

          const canBlit = glReady && el && c.width >= 2 && c.height >= 2
            && c.width <= previewMaxTexSize && c.height <= previewMaxTexSize
            && !c.holding
            && (el.tagName !== 'VIDEO' || hasDecodableFrame(el));
          if (canBlit) {
            const col = i % grid.cols;
            const row = Math.floor(i / grid.cols);
            const tileW = (previewGL.drawingBufferWidth || atlasW) / grid.cols;
            const tileH = (previewGL.drawingBufferHeight || atlasH) / grid.rows;
            const tileX = col * tileW;
            // WebGL viewport Y=0 is bottom; place row 0 at top to match Metal top-left UVs.
            const tileY = (grid.rows - 1 - row) * tileH;
            const srcAspect = c.width / c.height;
            const tileAspect = tileW / tileH;
            let drawW = tileW;
            let drawH = tileH;
            if (srcAspect > tileAspect) {
              drawH = tileW / srcAspect;
            } else {
              drawW = tileH * srcAspect;
            }
            const drawX = Math.round(tileX + (tileW - drawW) * 0.5);
            const drawY = Math.round(tileY + (tileH - drawH) * 0.5);
            try {
              // Drain any prior GL error so we can detect non-throwing texImage2D failures and
              // avoid drawing the previous tile's pixels into this slot.
              if (previewGL.getError && previewGL.NO_ERROR !== undefined) {
                for (let g = 0; g < 8 && previewGL.getError() !== previewGL.NO_ERROR; g++) {}
              }
              previewGL.viewport(drawX, drawY, Math.max(2, Math.round(drawW)), Math.max(2, Math.round(drawH)));
              previewGL.texImage2D(previewGL.TEXTURE_2D, 0, previewGL.RGBA, previewGL.RGBA, previewGL.UNSIGNED_BYTE, el);
              const uploadErr = (previewGL.getError && previewGL.NO_ERROR !== undefined)
                ? previewGL.getError() : 0;
              if (uploadErr === 0) {
                previewGL.drawArrays(previewGL.TRIANGLE_STRIP, 0, 4);
                hasFrame = true;
              }
            } catch (err) {
              const isSecurity = !!(err && (err.name === 'SecurityError' || String(err).includes('SecurityError')));
              if (isSecurity) corsBlocked = true;
            }
          }

          let currentTime = 0;
          let duration = 0;
          let isLive = true;
          let isMuted = false;
          let isAudible = false;
          let isPiP = false;
          if (sourceMode === 'video') {
            const dur = Number.isFinite(el.duration) && el.duration > 0 ? el.duration : 0;
            isLive = !Number.isFinite(el.duration) || el.duration <= 0 || el.duration > 86400 * 7;
            currentTime = Number.isFinite(el.currentTime) && el.currentTime >= 0
              ? Math.round(el.currentTime * 10) / 10 : 0;
            duration = isLive ? 0 : Math.round(dur * 10) / 10;
            isMuted = forceMuteState === true || !!el.muted || el.volume === 0;
            isAudible = !!c.audible;
            isPiP = !!c.inPiP;
          }
          items.push({
            id: entry.id,
            index: entry.rankIndex,
            tileIndex: i,
            mode: sourceMode,
            width: c.width,
            height: c.height,
            isActive: entry.isActive,
            isPlaying: !!c.playing,
            isMuted,
            isAudible,
            isPiP,
            currentTime,
            duration,
            isLive,
            corsBlocked: corsBlocked || (entry.isActive && lastCORSBlocked),
            hasFrame
          });
        }

        const payload = {
          type: 'sourceSnapshots',
          mode: sourceMode,
          count: list.length,
          activeIndex: activeIdx,
          atlasCols: grid.cols,
          atlasRows: grid.rows,
          atlasWidth: atlasW,
          atlasHeight: atlasH,
          items
        };
        // Ignore rapidly changing currentTime when deduplicating metadata reports.
        const sig = JSON.stringify({
          mode: payload.mode,
          count: payload.count,
          activeIndex: payload.activeIndex,
          atlasCols: payload.atlasCols,
          atlasRows: payload.atlasRows,
          items: items.map(it => [it.id, it.index, it.tileIndex, it.width, it.height, it.isActive, it.isPlaying, it.isAudible, it.isPiP, it.duration, it.isLive, it.corsBlocked, it.hasFrame])
        });
        if (!forceReport && sig === previewLastSignature) return;
        previewLastSignature = sig;
        try {
          console.debug('__VJDECK_MSG__:' + JSON.stringify(payload));
        } catch (_) {}
      }

      function schedulePreviewAtlasLoop() {
        if (!previewActive || previewRafId !== null) return;
        const step = () => {
          previewRafId = null;
          if (!previewActive) return;
          const now = performance.now();
          if (now - previewLastDrawAt >= 32) {
            previewLastDrawAt = now;
            renderPreviewAtlasFrame(false);
          }
          previewRafId = window.requestAnimationFrame(step);
        };
        previewRafId = window.requestAnimationFrame(step);
      }

      window.__vjdeckStartPreviewAtlas = function() {
        previewActive = true;
        previewOrderIds = [];
        previewLastSignature = '';
        previewLastDrawAt = performance.now();
        renderPreviewAtlasFrame(true);
        schedulePreviewAtlasLoop();
      };

      window.__vjdeckStopPreviewAtlas = function() {
        closePreviewAtlasWindow();
      };

      window.__vjdeckCaptureSourceSnapshots = function() {
        if (!previewActive) return;
        renderPreviewAtlasFrame(true);
      };

      window.__vjdeckSelectSource = function(sourceId) {
        const list = sourceMode === 'canvas' ? getCanvasCandidates() : getVideoCandidates();
        if (!list.length) return;
        const match = list.find(c => getSourceId(c.el) === sourceId);
        if (!match) {
          // The clicked source vanished before selection: refresh the picker instead of switching
          // the live Deck to a different element that moved into the old index.
          if (previewActive) renderPreviewAtlasFrame(true);
          return;
        }
        pinnedElement = match.el;
        lastCORSBlocked = false;
        if (sourceMode === 'canvas') {
          canvasTarget = match.el;
          if (match.el.width > 0 && match.el.height > 0) {
            blitElement(match.el, match.el.width, match.el.height);
          }
        }
        report(true);
      };

      function activeTargetVideo() {
        const list = getVideoCandidates();
        if (!list.length) return null;
        return list[preferredIndex(list)].el;
      }

      window.__vjdeckTogglePlayPause = function() {
        const v = activeTargetVideo();
        if (!v) return;
        if (v.paused) {
          const p = v.play();
          if (p && p.catch) p.catch(() => {});
        } else {
          v.pause();
        }
        setTimeout(() => report(true), 60);
      };

      window.__vjdeckSeek = function(seconds) {
        const v = activeTargetVideo();
        if (!v || !Number.isFinite(v.duration) || v.duration <= 0) return;
        const target = Math.max(0, Math.min(v.duration, Number(seconds) || 0));
        try { v.currentTime = target; } catch (_) {}
        report(true);
      };

      window.__vjdeckSetPlaying = function(playing) {
        const v = activeTargetVideo();
        if (!v) return;
        if (playing) {
          if (v.paused) {
            const p = v.play();
            if (p && p.catch) p.catch(() => {});
          }
        } else if (!v.paused) {
          v.pause();
        }
        setTimeout(() => report(true), 60);
      };

      function playbackRangeSeconds(v) {
        if (rangeStart === null || !v) return null;
        const d = v.duration;
        if (!Number.isFinite(d) || d <= 0 || d > 86400 * 7) return null;
        return { start: rangeStart * d, end: rangeEnd * d };
      }

      // Keeps the active video inside the Deck's playback range: playback from outside it (or from
      // its out point) starts at the in point, and reaching the out point loops or pauses there.
      // Ads keep their own timeline.
      function enforcePlaybackRange(v, starting) {
        if (v !== activeVideo || (v.paused && !starting)) return;
        const r = playbackRangeSeconds(v);
        if (!r) return;
        const t = v.currentTime;
        const atEnd = t >= r.end - 0.04;
        if (!atEnd && t >= r.start - 0.05) return;
        if (isAdPlaying(v)) return;
        if (starting || !atEnd || loopOverride) {
          try { v.currentTime = r.start; } catch (_) {}
        } else {
          try { v.pause(); } catch (_) {}
          try { v.currentTime = r.end; } catch (_) {}
          setTimeout(() => report(true), 0);
        }
      }

      window.__vjdeckSetPlaybackRange = function(start, end) {
        const s = Number(start);
        const e = Number(end);
        if (start === null || end === null || !Number.isFinite(s) || !Number.isFinite(e) || e <= s) {
          rangeStart = null;
          rangeEnd = null;
        } else {
          rangeStart = Math.max(0, Math.min(1, s));
          rangeEnd = Math.max(0, Math.min(1, e));
          const v = activeTargetVideo();
          if (v) enforcePlaybackRange(v, false);
        }
        report(true);
      };

      window.__vjdeckSetLoop = function(enabled) {
        loopOverride = !!enabled;
        syncVideoLoop(activeTargetVideo());
        report(true);
      };

      window.__vjdeckCuePreview = function(cueSeconds) {
        const v = activeTargetVideo();
        if (!v) return;
        if (Number.isFinite(v.duration) && v.duration > 0) {
          const target = Math.max(0, Math.min(v.duration, Number(cueSeconds) || 0));
          if (Math.abs(v.currentTime - target) > 0.05) {
            try { v.currentTime = target; } catch (_) {}
          }
        }
        const p = v.play();
        if (p && p.catch) p.catch(() => {});
        setTimeout(() => report(true), 40);
      };

      window.__vjdeckCueStop = function(cueSeconds) {
        const v = activeTargetVideo();
        if (!v) return;
        try { v.pause(); } catch (_) {}
        if (Number.isFinite(v.duration) && v.duration > 0) {
          const target = Math.max(0, Math.min(v.duration, Number(cueSeconds) || 0));
          try { v.currentTime = target; } catch (_) {}
        }
        setTimeout(() => {
          if (v.readyState >= 2 && v.videoWidth > 0 && v.videoHeight > 0) {
            blitElement(v, v.videoWidth, v.videoHeight);
          }
          report(true);
        }, 40);
      };

      window.__vjdeckSetVolume = function(vol) {
        const clamped = Math.max(0, Math.min(1, Number(vol)));
        if (!Number.isFinite(clamped)) return;
        const unmuting = clamped > 0.001;
        const target = unmuting ? activeTargetVideo() : null;
        if (unmuting) {
          forceMuteState = null;
        }
        const videos = [];
        collectElements(document, 'VIDEO', videos);
        for (const v of videos) {
          try {
            v.volume = clamped;
            if (unmuting && v === target && v.muted) {
              v.muted = false;
            }
          } catch (_) {}
        }
        try {
          document.querySelectorAll('audio').forEach(a => {
            a.volume = clamped;
            if (unmuting && a.muted) a.muted = false;
          });
        } catch (_) {}
        report(true);
      };

      // Tab-level mute is enforced by CEF (`SetAudioMuted`) without mutating DOM `.muted`, so
      // page-muted previews stay distinct and lifting tab mute never overrides page decisions.
      window.__vjdeckSetMuted = function(muted) {
        forceMuteState = muted ? true : null;
        report(true);
      };

      window.__vjdeckSetPlaybackRate = function(rate) {
        const v = activeTargetVideo();
        if (!v) return;
        const r = Math.max(0.25, Math.min(2.0, Number(rate) || 1.0));
        try { v.playbackRate = r; } catch (_) {}
        report(true);
      };

      window.__vjdeckPauseAll = function() {
        const videos = [];
        collectElements(document, 'VIDEO', videos);
        for (const v of videos) {
          try { v.pause(); } catch (_) {}
        }
        try {
          document.querySelectorAll('audio').forEach(a => { a.pause(); });
        } catch (_) {}
        report(true);
      };

      ['play', 'pause', 'playing', 'ended', 'loadedmetadata', 'loadeddata', 'canplay', 'seeked', 'resize', 'ratechange', 'volumechange'].forEach(evt => {
        document.addEventListener(evt, (e) => {
          if (sourceMode === 'video' && e.target && e.target.tagName === 'VIDEO') {
            const v = e.target;
            if (evt === 'play') {
              notePlayStarted(v);
              explicitPausedURL.delete(v);
            }
            if (evt === 'pause') {
              seenPlaying.delete(v);
              if (!internalReloading.has(v)) explicitPausedURL.set(v, mediaURLWithoutHash(v));
            }
            if (evt === 'ended') seenPlaying.delete(v);
            if (v === activeVideo) {
              syncVideoLoop(v);
            }
            if (evt === 'play' && v === activeVideo && rangeStart !== null) {
              enforcePlaybackRange(v, true);
            }
            if (evt === 'ended' && loopOverride && v === activeVideo && !isAdPlaying(v)) {
              try {
                const range = playbackRangeSeconds(v);
                v.currentTime = range ? range.start : 0;
                const p = v.play();
                if (p && p.catch) p.catch(() => {});
              } catch (_) {}
            }
            if (v === activeVideo && v.readyState >= 2 && v.videoWidth > 0 && v.videoHeight > 0) {
              blitElement(v, v.videoWidth, v.videoHeight);
            }
            if (evt === 'loadeddata' && v === activeVideo) {
              armVideoFrameCallback(v);
            }
          }
          report(false);
        }, true);
      });

      // Backstop for the per-frame range check (e.g. no requestVideoFrameCallback).
      document.addEventListener('timeupdate', (e) => {
        if (rangeStart !== null && e.target && e.target === activeVideo) enforcePlaybackRange(e.target, false);
      }, true);

      // Focus moves report right away; activeElement settles after focusout and blur.
      const reportFocusChange = () => setTimeout(() => report(false), 0);
      document.addEventListener('focusin', reportFocusChange, true);
      document.addEventListener('focusout', reportFocusChange, true);
      window.addEventListener('focus', reportFocusChange);
      window.addEventListener('blur', reportFocusChange);

      setInterval(() => report(false), 180);
      report(true);
    })();
    """#
}
