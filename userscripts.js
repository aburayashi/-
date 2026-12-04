// Invidious モード用ユーザースクリプト。
// ページ内の <video> 要素をビューポート全面に固定表示して、
// 事実上のフルスクリーン再生にする。
// (WKWebView ではサイト側の Fullscreen API が効かないための代替策)
(function () {
  function fitVideo() {
    var v = document.querySelector('video');
    if (!v) { return; }
    v.style.position = 'fixed';
    v.style.inset = '0';
    v.style.width = '100vw';
    v.style.height = '100vh';
    v.style.objectFit = 'contain';
    v.style.background = '#000';
    v.style.zIndex = '2147483647';
  }

  // プレーヤーが遅れて生成される場合に備えて数秒間リトライする。
  var count = 0;
  var timer = setInterval(function () {
    fitVideo();
    count += 1;
    if (document.querySelector('video') || count > 20) {
      clearInterval(timer);
    }
  }, 500);

  document.addEventListener('DOMContentLoaded', fitVideo);
  fitVideo();
})();
