// Keep authenticated data and documents out of Cache Storage.
self.addEventListener('install', event => {
  event.waitUntil(self.skipWaiting());
});

self.addEventListener('activate', event => {
  event.waitUntil((async () => {
    for (const key of await caches.keys()) {
      if (key.startsWith('patafix-')) await caches.delete(key);
    }
    await self.clients.claim();
  })());
});

self.addEventListener('fetch', event => {
  const request = event.request;
  if (request.method === 'GET' && request.mode === 'navigate' &&
      new URL(request.url).origin === self.location.origin) {
    // no-cache: always checks the server, but reuses the downloaded page when it has not changed.
    event.respondWith(fetch(request, { cache: 'no-cache' }));
  }
});
