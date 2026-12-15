// PageTranslator.js
// Extracts visible text nodes, keeps originals, applies translations in place,
// and notifies Swift when the page adds new content (for real-time translation).
(function () {
  if (window.__wtInstalled) return;
  window.__wtInstalled = true;

  var nextId = 1;
  var records = new Map(); // id -> {node, original, applied, prefix, suffix, state}
  var nodeIds = new WeakMap(); // text node -> id
  var applying = false;
  var notifyTimer = null;

  var SKIP_TAGS = {
    SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEXTAREA: 1, INPUT: 1,
    CODE: 1, PRE: 1, SVG: 1, CANVAS: 1, IFRAME: 1, SELECT: 1, OPTION: 1
  };

  function isVisible(el) {
    if (!el || el.nodeType !== 1) return true;
    var style = window.getComputedStyle ? window.getComputedStyle(el) : null;
    if (style && (style.display === 'none' || style.visibility === 'hidden')) return false;
    return true;
  }

  function hasLetters(text) {
    // Letters, kana, hangul, han, cyrillic, arabic, thai, devanagari...
    return /[\p{L}]/u.test(text);
  }

  function extract(limit) {
    limit = limit || 400;
    var out = [];
    if (!document.body) return out;
    var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
      acceptNode: function (node) {
        var parent = node.parentElement;
        if (!parent || SKIP_TAGS[parent.tagName]) return NodeFilter.FILTER_REJECT;
        if (parent.closest && parent.closest('script,style,noscript,textarea,code,pre,svg,[contenteditable="true"]')) {
          return NodeFilter.FILTER_REJECT;
        }
        var text = node.nodeValue || '';
        if (text.trim().length < 2 || !hasLetters(text)) return NodeFilter.FILTER_REJECT;
        if (!isVisible(parent)) return NodeFilter.FILTER_REJECT;
        return NodeFilter.FILTER_ACCEPT;
      }
    });

    var node;
    while ((node = walker.nextNode()) && out.length < limit) {
      var existingId = nodeIds.get(node);
      if (existingId) {
        var rec = records.get(existingId);
        if (rec) {
          if (node.nodeValue === rec.applied || node.nodeValue === rec.original) {
            continue; // already handled, unchanged
          }
          // Page changed this text itself (SPA update): treat as new.
          records.delete(existingId);
          nodeIds.delete(node);
        }
      }
      var raw = node.nodeValue || '';
      var match = raw.match(/^(\s*)([\s\S]*?)(\s*)$/);
      var core = match ? match[2] : raw.trim();
      if (core.length < 2) continue;
      var id = String(nextId++);
      records.set(id, {
        node: node,
        original: raw,
        applied: raw,
        prefix: match ? match[1] : '',
        suffix: match ? match[3] : '',
        state: 'pending'
      });
      nodeIds.set(node, id);
      out.push({ id: id, text: core });
    }
    return out;
  }

  function applyTranslations(map) {
    applying = true;
    var count = 0;
    try {
      Object.keys(map || {}).forEach(function (id) {
        var rec = records.get(id);
        if (!rec || !rec.node.isConnected) return;
        rec.applied = rec.prefix + map[id] + rec.suffix;
        rec.node.nodeValue = rec.applied;
        rec.state = 'translated';
        count++;
      });
    } finally {
      applying = false;
    }
    return count;
  }

  function setMode(translated) {
    applying = true;
    try {
      records.forEach(function (rec) {
        if (rec.node.isConnected && rec.state === 'translated') {
          rec.node.nodeValue = translated ? rec.applied : rec.original;
        }
      });
    } finally {
      applying = false;
    }
    return true;
  }

  function notify() {
    if (applying) return;
    if (notifyTimer) clearTimeout(notifyTimer);
    notifyTimer = setTimeout(function () {
      try {
        window.webkit.messageHandlers.wt.postMessage({ type: 'newContent' });
      } catch (e) { /* handler not registered */ }
    }, 900);
  }

  if (window.MutationObserver && document.body) {
    var observer = new MutationObserver(function (mutations) {
      if (applying) return;
      for (var i = 0; i < mutations.length; i++) {
        if (mutations[i].addedNodes.length > 0 || mutations[i].type === 'characterData') {
          notify();
          return;
        }
      }
    });
    observer.observe(document.body, { childList: true, subtree: true, characterData: true });
  }

  // ---- Video subtitles ----
  var subtitleOverlay = null;
  var subtitleTimeline = null;
  var subtitleTimer = null;
  var cueTimer = null;
  var lastCueText = '';
  var hideTimer = null;

  function ensureOverlay() {
    if (!subtitleOverlay) {
      subtitleOverlay = document.createElement('div');
      subtitleOverlay.id = '__wtSubtitle';
      subtitleOverlay.style.cssText =
        'position:fixed;left:50%;bottom:8%;transform:translateX(-50%);' +
        'max-width:92%;padding:8px 16px;background:rgba(0,0,0,0.68);color:#fff;' +
        'font-size:20px;line-height:1.45;text-align:center;border-radius:10px;' +
        'z-index:2147483647;pointer-events:none;display:none;' +
        'font-family:-apple-system,sans-serif;white-space:pre-wrap;';
    }
    var host = document.fullscreenElement || document.body;
    if (host && subtitleOverlay.parentNode !== host) host.appendChild(subtitleOverlay);
    return subtitleOverlay;
  }

  function showSubtitle(text) {
    var el = ensureOverlay();
    if (!text) { el.style.display = 'none'; return true; }
    el.textContent = text;
    el.style.display = 'block';
    if (hideTimer) clearTimeout(hideTimer);
    if (!subtitleTimeline) {
      hideTimer = setTimeout(function () { el.style.display = 'none'; }, 7000);
    }
    return true;
  }

  function findVideo() {
    var videos = Array.prototype.slice.call(document.querySelectorAll('video'));
    if (!videos.length) return null;
    // Prefer a playing / largest video.
    videos.sort(function (a, b) {
      var score = function (v) {
        var r = v.getBoundingClientRect ? v.getBoundingClientRect() : { width: 0, height: 0 };
        return (v.paused ? 0 : 100000000) + r.width * r.height;
      };
      return score(b) - score(a);
    });
    return videos[0];
  }

  function currentCueText(video) {
    // 1) Standard text tracks (WebVTT etc.)
    if (video && video.textTracks) {
      for (var i = 0; i < video.textTracks.length; i++) {
        var track = video.textTracks[i];
        if (track.kind !== 'subtitles' && track.kind !== 'captions') continue;
        if (track.mode === 'disabled') track.mode = 'hidden';
        var cues = track.activeCues;
        if (cues && cues.length) {
          var parts = [];
          for (var j = 0; j < cues.length; j++) {
            var t = (cues[j].text || '').replace(/<[^>]+>/g, '').trim();
            if (t) parts.push(t);
          }
          if (parts.length) return parts.join('\n');
        }
      }
    }
    // 2) Player-rendered captions in the DOM (YouTube CC, Video.js, etc.)
    var selectors = [
      '.ytp-caption-segment',
      '.vjs-text-track-cue',
      '.jw-text-track-cue',
      '[class*="caption-segment"]',
      '[class*="subtitle-text"]'
    ];
    for (var s = 0; s < selectors.length; s++) {
      var els = document.querySelectorAll(selectors[s]);
      var texts = [];
      for (var k = 0; k < els.length; k++) {
        var txt = (els[k].textContent || '').trim();
        if (txt && texts.indexOf(txt) === -1) texts.push(txt);
      }
      if (texts.length) return texts.join(' ');
    }
    return '';
  }

  function startVideoCaptions() {
    var video = findVideo();
    var info = {
      hasVideo: !!video,
      hasCaptions: false,
      src: '',
      duration: 0,
      pageLang: (document.documentElement && document.documentElement.lang) || ''
    };
    if (!video) return info;
    info.src = video.currentSrc || video.src || '';
    info.duration = isFinite(video.duration) ? video.duration : 0;
    if (video.textTracks) {
      for (var i = 0; i < video.textTracks.length; i++) {
        var track = video.textTracks[i];
        if (track.kind === 'subtitles' || track.kind === 'captions') {
          info.hasCaptions = true;
          if (track.mode === 'disabled') track.mode = 'hidden';
        }
      }
    }
    ensureOverlay();
    if (cueTimer) clearInterval(cueTimer);
    lastCueText = '';
    cueTimer = setInterval(function () {
      if (subtitleTimeline) return; // timeline mode drives the overlay
      var v = findVideo();
      var text = currentCueText(v);
      if (text && text !== lastCueText) {
        lastCueText = text;
        try {
          window.webkit.messageHandlers.wt.postMessage({ type: 'cue', text: text });
        } catch (e) { /* handler not registered */ }
      }
    }, 350);
    return info;
  }

  function setSubtitleTimeline(segments) {
    subtitleTimeline = segments || [];
    ensureOverlay();
    if (subtitleTimer) clearInterval(subtitleTimer);
    subtitleTimer = setInterval(function () {
      var video = findVideo();
      if (!video || !subtitleTimeline) return;
      var t = video.currentTime || 0;
      var current = '';
      for (var i = 0; i < subtitleTimeline.length; i++) {
        var seg = subtitleTimeline[i];
        if (t >= seg.start && t <= seg.end) { current = seg.text; break; }
        if (seg.start > t) break;
      }
      var el = ensureOverlay();
      if (current) {
        if (el.textContent !== current) el.textContent = current;
        el.style.display = 'block';
      } else {
        el.style.display = 'none';
      }
    }, 250);
    return subtitleTimeline.length;
  }

  window.__wtExtract = extract;
  window.__wtApply = applyTranslations;
  window.__wtSetMode = setMode;
  window.__wtStartVideoCaptions = startVideoCaptions;
  window.__wtShowSubtitle = showSubtitle;
  window.__wtSetSubtitleTimeline = setSubtitleTimeline;
})();
