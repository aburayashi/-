// Invidious モード用ユーザースクリプト。
// ページ内の <video> 要素をビューポート全面に固定表示して、
// 事実上のフルスクリーン再生にする。
// (WKWebView ではサイト側の Fullscreen API が効かないための代替策)
//
// v2: プレーヤーの差し替えに MutationObserver で追随し、
//     window.__mbFit ('cover' = 外枠なしで全面 / 'contain' = 比率そのまま)
//     を切り替えられるようにした。初期値は 'contain' (リモコンで切替可能)。
(function () {
  if (typeof window.__mbFit !== 'string') { window.__mbFit = 'contain'; }

  function apply() {
    var v = document.querySelector('video');
    if (document.documentElement) {
      document.documentElement.style.background = '#000';
    }
    if (document.body) {
      document.body.style.margin = '0';
      document.body.style.background = '#000';
    }
    if (!v) { return; }
    var s = v.style;
    s.position = 'fixed';
    s.inset = '0';
    s.left = '0';
    s.top = '0';
    s.width = '100vw';
    s.height = '100vh';
    s.margin = '0';
    s.padding = '0';
    s.border = '0';
    s.objectFit = window.__mbFit;
    s.background = '#000';
    s.zIndex = '2147483647';
    // Invidious (video.js) のラッパーも全面に広げる。
    var c = null;
    if (v.closest) { c = v.closest('.video-js'); }
    if (c) {
      c.style.position = 'fixed';
      c.style.inset = '0';
      c.style.width = '100vw';
      c.style.height = '100vh';
      c.style.margin = '0';
      c.style.zIndex = '2147483646';
    }
  }

  window.__mbApplyFit = apply;

  function start() {
    apply();
    if (document.documentElement && window.MutationObserver) {
      var mo = new MutationObserver(function () { apply(); });
      mo.observe(document.documentElement, { childList: true, subtree: true });
    }
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', start);
  } else {
    start();
  }
  // プレーヤーの遅延生成・画質変更での要素差し替えに備えて定期的に再適用する。
  setInterval(apply, 1000);
})();
