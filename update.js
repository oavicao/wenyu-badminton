// 文羽羽球館：讓「加到主畫面」的 App 永遠是最新版
// 做法：記下目前網頁的版本標記（ETag），App 回到前景、從背景切回來、或每 5 分鐘檢查一次；
// 網站一有更新就自動重新載入。如果客人正在選時段或填表單，不打斷他，改成顯示「有新版本」按鈕。
(function () {
  if (!window.fetch || location.protocol === 'file:') return;
  var page = /admin\.html$/.test(location.pathname) ? 'admin.html' : 'index.html';
  var tag = null, checking = false, bar = null;

  function sig() {
    return fetch(page + '?v=' + Date.now(), { method: 'HEAD', cache: 'no-store' })
      .then(function (r) { return r.ok ? (r.headers.get('etag') || r.headers.get('last-modified')) : null; })
      .catch(function () { return null; });
  }
  function busy() {
    return !!document.querySelector('dialog[open]') || (typeof window.__wenyuBusy === 'function' && window.__wenyuBusy());
  }
  function show() {
    if (bar) return;
    bar = document.createElement('button');
    bar.type = 'button';
    bar.textContent = '有新版本，點這裡更新';
    bar.setAttribute('style', 'position:fixed;left:50%;transform:translateX(-50%);top:calc(78px + env(safe-area-inset-top));z-index:9999;' +
      'background:#c9a467;color:#1a1612;border:0;border-radius:999px;padding:12px 20px;font:700 15px/1.2 system-ui,sans-serif;box-shadow:0 6px 20px #0004;min-height:44px');
    bar.id = 'updBar';
    bar.addEventListener('click', function () { if (typeof window.__wenyuBeforeReload === 'function') window.__wenyuBeforeReload(); location.reload(); });
    document.body.appendChild(bar);
  }
  function check() {
    if (checking || document.visibilityState === 'hidden') return;
    checking = true;
    if (navigator.serviceWorker && navigator.serviceWorker.getRegistration) {
      navigator.serviceWorker.getRegistration().then(function (r) { if (r) r.update().catch(function () {}); }).catch(function () {});
    }
    sig().then(function (s) {
      checking = false;
      if (!s) return;
      if (tag === null) { tag = s; return; }
      if (s === tag) return;
      tag = s;
      if (busy()) show(); else location.reload();
    });
  }
  window.__wenyuCheckUpdate = check;
  check();
  document.addEventListener('visibilitychange', function () { if (document.visibilityState === 'visible') check(); });
  window.addEventListener('pageshow', function (e) { if (e.persisted) check(); });
  window.addEventListener('focus', check);
  setInterval(check, 5 * 60 * 1000);
})();
