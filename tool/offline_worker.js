// The staging step embeds byte digests for this exact Web build.
importScripts('sableen-stream.js');
const assets = __SABLEEN_ASSETS__;
const base = self.registration.scope;
const prefix = `sableen-shell:${base}:`;
const cacheName = `${prefix}__SABLEEN_VERSION__`;
const files = new Set(assets.map(([file]) => new URL(file, base).href));

// Cache.addAll buffers the entire batch for integrity verification. A large
// font or Wasm module can occupy a batch by itself. Only an activated worker
// serves this version's cache, so partial batches never replace the old shell.
async function cacheShell(cache) {
  const batch = [];
  let bytes = 0;
  for (const [file, integrity, size] of assets) {
    if (batch.length && (batch.length >= 8 || bytes + size > 8 * 1024 * 1024)) {
      await cache.addAll(batch);
      batch.length = 0;
      bytes = 0;
    }
    batch.push(new Request(new URL(file, base), { integrity, cache: 'reload' }));
    bytes += size;
  }
  if (batch.length) await cache.addAll(batch);
}

self.addEventListener('message', event => {
  if (event.data === 'sableen-activate') event.waitUntil(self.skipWaiting());
});

self.addEventListener("install", (event) => {
  event.waitUntil(
    (async () => {
      const cache = await caches.open(cacheName);
      try {
        // The fixed and versioned script URLs can refer to the same shell.
        const cached = await cache.keys();
        if (cached.length !== files.size || !cached.every(request => files.has(request.url))) {
          await cacheShell(cache);
        }
        if (self.registration.active?.scriptURL !== self.location.href)
          await self.skipWaiting();
      } catch (error) {
        await caches.delete(cacheName);
        throw error;
      }
    })(),
  );
});

self.addEventListener("activate", (event) => {
  event.waitUntil(
    (async () => {
      for (const name of await caches.keys()) {
        if (name.startsWith(prefix) && name !== cacheName)
          await caches.delete(name);
      }
    })(),
  );
});

self.addEventListener("fetch", (event) => {
  if (event.request.method !== "GET") return;
  if (isSableenMediaRequest(event.request)) return;
  const url = new URL(event.request.url);
  url.search = "";
  const key = url.href === base ? new URL("index.html", base).href : url.href;
  if (!files.has(key)) return;
  event.respondWith(
    (async () => {
      const cache = await caches.open(cacheName);
      return (await cache.match(key)) ?? fetch(event.request);
    })(),
  );
});
