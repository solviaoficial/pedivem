/* Pedivem · somente arquivos públicos. Pedidos e sessão nunca passam pelo cache. */
const V = 'pedivem-app-v1';
const SHELL = ['./', './manifest.webmanifest', '../assets/icon-192.png', '../assets/favicon.svg'];
const home = new URL('./', self.location).href;
const assets = new URL('../assets/', home).href;
const CDN = ['cdn.jsdelivr.net', 'cdnjs.cloudflare.com', 'fonts.googleapis.com', 'fonts.gstatic.com'];

self.addEventListener('install', e => {
  e.waitUntil(caches.open(V).then(c => c.addAll(SHELL)).then(() => self.skipWaiting()));
});
self.addEventListener('activate', e => {
  // O domínio pode hospedar outros aplicativos, cada um com seus próprios caches.
  e.waitUntil(self.clients.claim());
});

async function fromCache(key) {
  try { return await caches.match(key, {cacheName: V}); } catch { return undefined; }
}

function download(e, key, page) {
  const response = fetch(e.request);
  // O armazenamento pode estar cheio ou indisponível. Não atrasar a resposta de rede.
  e.waitUntil(response.then(r => {
    if (page && (!r.ok || r.redirected || !r.headers.get('content-type')?.includes('text/html'))) return;
    if (!r.ok && r.type !== 'opaque') return;
    const copy = r.clone();
    return caches.open(V).then(cache => cache.put(key, copy));
  }).catch(() => {}));
  return response;
}

self.addEventListener('fetch', e => {
  const req = e.request;
  if (req.method !== 'GET' || req.headers.has('authorization') || req.headers.has('range')) return;
  const url = new URL(req.url);
  if (req.mode === 'navigate') {
    if (url.origin + url.pathname !== home && url.origin + url.pathname !== home + 'index.html') return;
    // Uma falha temporária do servidor não deve substituir a última página válida.
    e.respondWith(download(e, home, true).then(async r =>
      r.status >= 500 ? (await fromCache(home)) || r : r
    ).catch(async () => (await fromCache(home)) || Response.error()));
    return;
  }
  if (url.protocol === 'https:' && CDN.includes(url.hostname)) {
    // As bibliotecas têm versão na URL. CSS de fontes pode mudar com a mesma URL.
    const hit = fromCache(req);
    const net = hit.then(cached => {
      if (cached && url.hostname !== 'fonts.googleapis.com') return cached;
      return download(e, req, false);
    });
    e.waitUntil(net.then(() => {}, () => {}));
    e.respondWith(hit.then(cached => cached || net));
    return;
  }
  if (url.href.startsWith(assets) || url.href === home + 'manifest.webmanifest') {
    const net = download(e, req, false).catch(() => Response.error());
    e.respondWith(fromCache(req).then(cached => cached || net));
  }
});
self.addEventListener('notificationclick', e => {
  e.notification.close();
  e.waitUntil(self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then(cs => {
    const c = cs.find(x => x.url.includes('/app/'));
    if (c) return c.focus();
    return self.clients.openWindow('./');
  }));
});
