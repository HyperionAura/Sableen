function isSableenMediaRequest(request) {
  return request.method === 'GET' && (
    ['audio', 'video'].includes(request.destination) ||
    (request.destination === '' && request.headers.get('Cache-Control') === 'no-store')
  );
}

// A prefix belongs to the page that prepared it. Browser HTTP caching remains
// disabled and a worker restart naturally falls back to the original request.
const playingPrefixes = new Map();

function cachedRange(request, entry) {
  const range = /^bytes=(\d+)-(\d*)$/i.exec(request.headers.get('Range') || '');
  if (!range || request.headers.has('If-Range')) return null;
  const start = Number(range[1]);
  const end = range[2] ? Math.min(Number(range[2]) + 1, entry.size) : entry.size;
  if (start >= entry.data.size || end <= start) return null;
  const split = Math.min(end, entry.data.size);
  let reader = entry.data.slice(start, split).stream().getReader();
  let remaining = split < end;
  const abort = new AbortController();
  const body = new ReadableStream({
    async pull(controller) {
      const chunk = await reader.read();
      if (!chunk.done) return controller.enqueue(chunk.value);
      if (!remaining) return controller.close();
      remaining = false;
      const bytes = `${split}-${end - 1}`;
      const tail = await fetch(entry.url, {
        headers: {Range: `bytes=${bytes}`}, signal: abort.signal,
        mode: 'cors', credentials: 'omit', cache: 'no-store', redirect: 'error',
      });
      if (tail.status !== 206 || tail.headers.get('Content-Range') !== `bytes ${bytes}/${entry.size}` ||
          (entry.etag && tail.headers.get('ETag') !== entry.etag)) {
        abort.abort();
        throw new Error('Media range changed');
      }
      reader = tail.body.getReader();
      const first = await reader.read();
      if (first.done) throw new Error('Empty media range');
      controller.enqueue(first.value);
    },
    cancel() { abort.abort(); return reader.cancel(); },
  });
  return new Response(body, {status: 206, headers: {
    'Content-Type': 'video/mp4', 'Accept-Ranges': 'bytes', 'Cache-Control': 'no-store',
    'Content-Length': String(end - start), 'Content-Range': `bytes ${start}-${end - 1}/${entry.size}`,
  }});
}

self.addEventListener('fetch', event => {
  const request = event.request;
  if (!isSableenMediaRequest(request)) return;
  const entry = playingPrefixes.get(event.clientId);
  if (entry?.url === request.url && request.destination === 'video') {
    const response = cachedRange(request, entry);
    if (response) return event.respondWith(response);
  }
  const options = {mode: 'cors', credentials: 'omit', cache: 'no-store'};
  if (request.destination === 'video' && request.mode === 'no-cors' &&
      /^https:\/\/hongguoduanju\.com\/video\/public\/v1_[\w-]{8,128}\/360p\.mp4$/.test(request.url)) {
    // The public 10-second clips allow embedding but do not expose their
    // bytes to scripts. Keep CORS for ranged streams and script requests.
    options.mode = request.mode;
  } else if (request.destination === '') {
    // hls.js uses XHR for its playlists and segments. Enforce the policy here
    // so publishers need not allow a Cache-Control request header via CORS.
    options.headers = new Headers(request.headers);
    options.headers.delete('Cache-Control');
  }
  event.respondWith(fetch(request, options));
});

self.addEventListener('message', event => {
  if (event.data === 'sableen-media-policy') event.ports[0]?.postMessage('no-store');
  const id = event.source?.id;
  const entry = event.data;
  if (!id) return;
  if (entry?.type === 'sableen-release' && playingPrefixes.get(id)?.url === entry.url) {
    playingPrefixes.delete(id);
  } else if (entry?.type === 'sableen-prefix' && entry.data instanceof Blob &&
      entry.data.size <= 32 << 20 && entry.data.size <= entry.size && Number.isSafeInteger(entry.size)) {
    const expires = Date.now() + 300000;
    playingPrefixes.set(id, {...entry, expires});
    setTimeout(() => {
      if (playingPrefixes.get(id)?.expires === expires) playingPrefixes.delete(id);
    }, 300000);
  }
});
self.addEventListener('activate', event => event.waitUntil(self.clients.claim()));
