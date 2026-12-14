// Kantin Digital service worker: same-origin network-first. Permintaan ke Supabase/CDN tidak pernah di-cache
// (versi lama meng-cache respons API sehingga data stok/poin bisa basi).
const CACHE='kantin-digital-v3';const FILES=['./','./index.html','./manifest.json','./icon.svg','./qr.js'];
self.addEventListener('install',e=>{self.skipWaiting();e.waitUntil(caches.open(CACHE).then(c=>c.addAll(FILES)))});
self.addEventListener('activate',e=>e.waitUntil(caches.keys().then(k=>Promise.all(k.filter(x=>x!==CACHE).map(x=>caches.delete(x)))).then(()=>self.clients.claim())));
self.addEventListener('fetch',e=>{const r=e.request,u=new URL(r.url);if(r.method!=='GET'||u.origin!==location.origin||u.pathname.includes('/bpoin/'))return;
 e.respondWith(fetch(r).then(res=>{if(res.ok){const copy=res.clone();caches.open(CACHE).then(c=>c.put(r,copy))}return res}).catch(()=>caches.match(r).then(h=>h||caches.match('./index.html'))))});
