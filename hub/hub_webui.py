"""Minimalist mobile-friendly Web UI for kindle-hub (LAN & Tailscale)."""

WEBUI_HTML = r"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8"/>
<meta name="viewport" content="width=device-width, initial-scale=1"/>
<title>Kindle Hub</title>
<style>
  :root { --bg:#faf9f6; --card:#fff; --ink:#151515; --muted:#666; --line:#e4e2dc; --acc:#111; }
  * { box-sizing:border-box; }
  body { margin:0; font-family:-apple-system,BlinkMacSystemFont,"Inter","Segoe UI",sans-serif; background:var(--bg); color:var(--ink); line-height:1.45; }
  header { padding:18px 20px; border-bottom:1px solid var(--line); background:var(--card); display:flex; justify-content:space-between; align-items:center; flex-wrap:wrap; gap:10px; }
  header h1 { margin:0; font-family:Georgia,serif; font-size:1.35rem; letter-spacing:-0.02em; }
  .pill { font-size:0.8rem; padding:4px 10px; border:1px solid var(--line); border-radius:99px; color:var(--muted); background:#f5f4f0; }
  main { max-width:960px; margin:20px auto; padding:0 16px 60px; display:grid; gap:16px; grid-template-columns:repeat(auto-fit,minmax(310px,1fr)); }
  .card { background:var(--card); border:1px solid var(--line); border-radius:10px; padding:18px; }
  .card.full { grid-column:1 / -1; }
  h2 { margin:0 0 12px; font-size:0.85rem; text-transform:uppercase; letter-spacing:0.08em; color:var(--muted); }
  input[type=text], input[type=url], input[type=password], select, textarea {
    width:100%; padding:10px 12px; border:1px solid #d4d1c9; border-radius:7px; font-size:0.95rem; font-family:inherit; background:#fff;
  }
  .row { display:flex; gap:8px; margin-top:8px; flex-wrap:wrap; align-items:center; }
  button {
    padding:9px 14px; border:1px solid var(--acc); background:var(--acc); color:#fff;
    border-radius:7px; font-size:0.9rem; font-weight:600; cursor:pointer;
  }
  button.sec { background:#fff; color:var(--ink); border-color:#ccc; }
  button:disabled { opacity:0.5; cursor:wait; }
  .msg { margin-top:8px; font-size:0.86rem; color:#2b5d34; min-height:1.1em; }
  .msg.err { color:#b02a2a; }
  ul.list { list-style:none; padding:0; margin:8px 0 0; }
  ul.list li { padding:8px 0; border-bottom:1px solid var(--line); display:flex; justify-content:space-between; align-items:center; gap:8px; font-size:0.9rem; }
  ul.list li:last-child { border-bottom:none; }
  .meta { color:var(--muted); font-size:0.8rem; }
  .quote { font-family:Georgia,serif; font-style:italic; font-size:1.05rem; border-left:3px solid #222; padding-left:12px; margin:6px 0; }
  .btn-grid { display:grid; grid-template-columns:repeat(2,1fr); gap:8px; }
  label.chk { font-size:0.86rem; color:var(--muted); display:flex; align-items:center; gap:6px; }
</style>
</head>
<body>
<header>
  <div>
    <h1>Kindle Hub</h1>
    <div class="meta" id="subtitle">Loading status…</div>
  </div>
  <div class="row" style="margin:0">
    <span class="pill" id="inboxPill">Inbox: 0</span>
    <span class="pill" id="streakPill">Streak: --</span>
    <button class="sec" onclick="promptToken()" style="padding:5px 10px;font-size:0.8rem;">Token</button>
  </div>
</header>

<main>
  <!-- URL Clipper -->
  <section class="card">
    <h2>Clip Web / Substack / ArXiv → EPUB</h2>
    <input type="url" id="clipUrl" placeholder="https://… (article, Substack, Paul Graham, arXiv)"/>
    <input type="text" id="clipTitle" placeholder="Optional custom title" style="margin-top:8px"/>
    <div class="row">
      <button onclick="clipUrl(this)">Clip to Articles</button>
    </div>
    <div class="msg" id="clipMsg"></div>
  </section>

  <!-- Book / PDF Upload -->
  <section class="card">
    <h2>Send Book / PDF to Inbox</h2>
    <input type="file" id="bookFile" accept=".epub,.pdf,.mobi,.azw3,.cbz,.fb2"/>
    <div class="row">
      <select id="bookSubdir" style="flex:1">
        <option value="Books">Folder: Books/</option>
        <option value="Philosophy">Folder: Philosophy/</option>
        <option value="Academic-PDFs">Folder: Academic-PDFs/</option>
        <option value="Articles">Folder: Articles/</option>
      </select>
      <select id="pdfMode" style="flex:1">
        <option value="none">PDF: Keep Original</option>
        <option value="autocrop">PDF: Auto-Crop Margins</option>
        <option value="scan-boost">PDF: Scan Contrast Boost</option>
        <option value="reflow">PDF: k2pdfopt PW6 Reflow</option>
      </select>
    </div>
    <div class="row">
      <button onclick="uploadBook(this)">Queue for Kindle</button>
    </div>
    <div class="msg" id="uploadMsg"></div>
  </section>

  <!-- Open Catalog Book Search -->
  <section class="card full">
    <h2>Open Catalog Search (Project Gutenberg &amp; Internet Archive)</h2>
    <div class="row" style="margin-top:0">
      <input type="text" id="annasQ" placeholder="Book title or author…" style="flex:1" onkeydown="if(event.key==='Enter')searchAnnas()"/>
      <button onclick="searchAnnas(this)">Search</button>
    </div>
    <div class="msg" id="annasMsg"></div>
    <ul class="list" id="annasList"></ul>
  </section>

  <!-- Bedroom Glow LEDs -->
  <section class="card">
    <h2>Bedroom Glow LEDs</h2>
    <div class="btn-grid">
      <button class="sec" onclick="setGlow('off')">Lights Off</button>
      <button class="sec" onclick="setGlow('bedtime')">Bedtime Dim</button>
      <button class="sec" onclick="setGlow('reading')">Reading Warm</button>
      <button class="sec" onclick="setGlow('bright')">Full Bright</button>
    </div>
    <div class="msg" id="glowMsg"></div>
  </section>

  <!-- Pending Kindle Inbox -->
  <section class="card">
    <h2>Pending Kindle Inbox</h2>
    <div class="meta">Pulled automatically on next Kindle Pulse Sync.</div>
    <ul class="list" id="inboxList"><li class="meta">Empty</li></ul>
  </section>

  <!-- Daily Highlight & Knowledge -->
  <section class="card">
    <h2>Highlights &amp; Vocabulary</h2>
    <div id="flashbackBox" class="meta">Sync highlights from Kindle to see daily flashbacks.</div>
    <div class="row" style="margin-top:12px">
      <button class="sec" onclick="downloadAnki()">Download Anki Vocab TSV</button>
      <a href="/opds" target="_blank" style="font-size:0.86rem;color:#111;margin-left:auto;">OPDS Feed ↗</a>
    </div>
  </section>

  <!-- Sunday Long-Read Magazine Feeds -->
  <section class="card full">
    <h2>Weekly Sunday Long-Read Magazine</h2>
    <div class="row" style="margin-top:0">
      <input type="text" id="feedName" placeholder="Feed name (e.g. Aeon)" style="flex:1"/>
      <input type="url" id="feedUrl" placeholder="https://…/feed.rss" style="flex:2"/>
      <button class="sec" onclick="addFeed()">Add Feed</button>
      <button onclick="runDigest(this)">Generate Issue Now</button>
    </div>
    <div class="msg" id="digestMsg"></div>
    <ul class="list" id="feedList"></ul>
  </section>
</main>

<script>
let TOKEN = localStorage.getItem('kindle_hub_token') || '';
async function api(path, opts={}) {
  const headers = Object.assign({}, opts.headers || {});
  if (TOKEN) headers['Authorization'] = 'Bearer ' + TOKEN;
  const r = await fetch(path, Object.assign({}, opts, { headers }));
  if (r.status === 401) {
    promptToken();
    throw new Error('Unauthorized — enter Hub Bearer token');
  }
  const data = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(data.error || ('HTTP ' + r.status));
  return data;
}
function promptToken() {
  const t = prompt('Enter Kindle Hub Bearer token (~/.config/kindle-hub/token):', TOKEN);
  if (t !== null) { TOKEN = t.trim(); localStorage.setItem('kindle_hub_token', TOKEN); refreshAll(); }
}
function setMsg(id, txt, err=false) {
  const el = document.getElementById(id);
  el.textContent = txt;
  el.className = err ? 'msg err' : 'msg';
}
async function refreshAll() {
  try {
    const d = await api('/v1/dashboard');
    const w = d.weather || {};
    document.getElementById('subtitle').textContent =
      `${w.city || 'Ottawa'} ${w.temp || '--'}C · ${w.condition || ''} · Goodreads: ${(d.goodreads||{}).label || 'OK'}`;
    document.getElementById('inboxPill').textContent = `Inbox: ${(d.inbox||{}).pending_count || 0}`;
    const st = d.stats || {};
    document.getElementById('streakPill').textContent = `Streak: ${st.streak_days || 0}d · Today ${st.today_mins || 0}m`;

    const fb = d.flashback;
    if (fb && fb.quote) {
      document.getElementById('flashbackBox').innerHTML =
        `<div class="quote">“${esc(fb.quote)}”</div><div class="meta">— ${esc(fb.book || '')}</div>`;
    }
    const items = (d.inbox && d.inbox.items) || [];
    const ul = document.getElementById('inboxList');
    ul.innerHTML = items.length ? items.map(it =>
      `<li><span><strong>${esc(it.filename)}</strong><br><span class="meta">${esc(it.dest_subdir)} · ${Math.round(it.size/1024)} KB</span></span></li>`
    ).join('') : '<li class="meta">Queue empty — all caught up.</li>';
  } catch (e) {
    document.getElementById('subtitle').textContent = e.message;
  }
  loadFeeds();
}
function esc(s) { return String(s||'').replace(/[&<>"]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c])); }
async function clipUrl(btn) {
  const url = document.getElementById('clipUrl').value.trim();
  const title = document.getElementById('clipTitle').value.trim();
  if (!url) return;
  btn.disabled = true; setMsg('clipMsg', 'Fetching & building EPUB…');
  try {
    const r = await api('/v1/clip', { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({url, title}) });
    setMsg('clipMsg', `Queued: ${r.filename} (${Math.round(r.size/1024)} KB)`);
    document.getElementById('clipUrl').value = ''; document.getElementById('clipTitle').value = '';
    refreshAll();
  } catch (e) { setMsg('clipMsg', e.message, true); } finally { btn.disabled = false; }
}
async function uploadBook(btn) {
  const f = document.getElementById('bookFile').files[0];
  if (!f) return setMsg('uploadMsg', 'Choose a file first.', true);
  btn.disabled = true; setMsg('uploadMsg', 'Uploading & processing…');
  try {
    const subdir = document.getElementById('bookSubdir').value;
    const pdfMode = document.getElementById('pdfMode').value;
    const q = new URLSearchParams({ filename: f.name, dest_subdir: subdir, pdf_mode: pdfMode });
    const r = await api('/v1/inbox/upload?' + q.toString(), { method:'POST', body: f });
    setMsg('uploadMsg', `Queued: ${r.filename} → ${r.dest_subdir}/`);
    document.getElementById('bookFile').value = '';
    refreshAll();
  } catch (e) { setMsg('uploadMsg', e.message, true); } finally { btn.disabled = false; }
}
async function searchAnnas(btn) {
  const q = document.getElementById('annasQ').value.trim();
  if (!q) return;
  if (btn) btn.disabled = true;
  setMsg('annasMsg', 'Searching open catalogs…');
  try {
    const r = await api('/v1/catalog/search?q=' + encodeURIComponent(q));
    const list = r.results || [];
    setMsg('annasMsg', `Found ${list.length} result(s)`);
    document.getElementById('annasList').innerHTML = list.map(b =>
      `<li><span><strong>${esc(b.title)}</strong> <span class="meta">${esc(b.author)} ${esc(b.year)} · ${(b.ext||'').toUpperCase()} · ${esc(b.size)}</span></span>
       <button class="sec" onclick='queueBook(${JSON.stringify(b.download_url)},${JSON.stringify(b.title)},${JSON.stringify(b.author)},this)'>Queue</button></li>`
    ).join('');
  } catch (e) { setMsg('annasMsg', e.message, true); } finally { if (btn) btn.disabled = false; }
}
async function queueBook(download_url, title, author, btn) {
  btn.disabled = true; btn.textContent = 'Downloading…';
  try {
    const r = await api('/v1/catalog/download', { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({download_url, title, author}) });
    btn.textContent = 'Queued ✓';
    setMsg('annasMsg', `Queued to Kindle Inbox: ${r.filename}`);
    refreshAll();
  } catch (e) { btn.disabled = false; btn.textContent = 'Retry'; setMsg('annasMsg', e.message, true); }
}
async function setGlow(preset) {
  setMsg('glowMsg', 'Sending…');
  try {
    const r = await api('/v1/glow', { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({preset}) });
    setMsg('glowMsg', `${r.label} ✓`);
  } catch (e) { setMsg('glowMsg', e.message, true); }
}
async function loadFeeds() {
  try {
    const r = await api('/v1/digest/feeds');
    const ul = document.getElementById('feedList');
    ul.innerHTML = (r.feeds||[]).map((f, idx) =>
      `<li><span><strong>${esc(f.name)}</strong> <span class="meta">${esc(f.url)}</span></span>
       <button class="sec" onclick="removeFeed(${idx})">Remove</button></li>`
    ).join('');
  } catch (e) {}
}
async function addFeed() {
  const name = document.getElementById('feedName').value.trim();
  const url = document.getElementById('feedUrl').value.trim();
  if (!name || !url) return;
  const r = await api('/v1/digest/feeds');
  const feeds = r.feeds || [];
  feeds.push({ name, url, category:'Custom', max_items:2, enabled:true });
  await api('/v1/digest/feeds', { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({feeds}) });
  document.getElementById('feedName').value = ''; document.getElementById('feedUrl').value = '';
  loadFeeds();
}
async function removeFeed(idx) {
  const r = await api('/v1/digest/feeds');
  const feeds = r.feeds || [];
  feeds.splice(idx, 1);
  await api('/v1/digest/feeds', { method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({feeds}) });
  loadFeeds();
}
async function runDigest(btn) {
  btn.disabled = true; setMsg('digestMsg', 'Compiling Sunday Long-Read EPUB (takes ~15-30s)…');
  try {
    const r = await api('/v1/digest/generate', { method:'POST', headers:{'Content-Type':'application/json'}, body:'{}' });
    setMsg('digestMsg', `Generated ${r.filename} (${r.articles} articles) — queued to Magazine/!`);
    refreshAll();
  } catch (e) { setMsg('digestMsg', e.message, true); } finally { btn.disabled = false; }
}
function downloadAnki() {
  window.open('/v1/vocab/anki.tsv' + (TOKEN ? '?token=' + encodeURIComponent(TOKEN) : ''), '_blank');
}
refreshAll();
</script>
</body>
</html>
"""
