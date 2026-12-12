/* Eski adres: kendini kaldırır ve açık sayfaları yeni adrese gönderir. */
self.addEventListener("install", function () { self.skipWaiting(); });
self.addEventListener("activate", function (event) {
  event.waitUntil((async function () {
    try { var keys = await caches.keys(); await Promise.all(keys.map(function (k) { return caches.delete(k); })); } catch (e) {}
    await self.registration.unregister();
    var list = await self.clients.matchAll({ type: "window" });
    list.forEach(function (c) { try { c.navigate("https://yakupgurpinar.github.io/ykp-takip/"); } catch (e) {} });
  })());
});
