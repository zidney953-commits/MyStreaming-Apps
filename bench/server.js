// =====================================================================
// Server uji kinerja MyStreaming (penelitian latensi & kuota)
//
// Menyediakan tiga mekanisme pembaruan untuk kejadian live streaming:
//   GET  /poll?session=ID&after=N   polling (1 permintaan = 1 unit kuota)
//   GET  /sse?session=ID            Server-Sent Events
//   WS   /ws?session=ID             WebSocket (pustaka ws)
// Pendukung:
//   GET  /time                      waktu server (koreksi offset jam, Cristian)
//   POST /session/start             mulai sesi + generator kejadian
//   POST /log                       klien mengirim waktu tampil tiap kejadian
//   POST /session/end               tutup sesi, tulis ringkasan kuota
//
// Semua hasil ditulis sebagai CSV di folder results/.
// Jalankan: npm install && node server.js   (port bawaan 4000)
// =====================================================================
import http from 'node:http';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { randomUUID } from 'node:crypto';
import { WebSocketServer } from 'ws';

const PORT = Number(process.env.PORT || 4000);
const OUT = process.env.OUT || path.join(import.meta.dirname, 'results');
const LEAD_MS = 2000; // jeda sebelum kejadian pertama agar klien sempat tersambung
const SELULER_DELAY_MS = 100; // emulasi jaringan seluler (+100 ms per respons/pesan)

fs.mkdirSync(OUT, { recursive: true });

function csv(file, header) {
  const p = path.join(OUT, file);
  if (!fs.existsSync(p)) fs.writeFileSync(p, header + '\n');
  return (row) => fs.appendFileSync(p, row.join(',') + '\n');
}
const writeEvent = csv('events.csv', 'session_id,seq,t_event');
const writeDisplay = csv('display.csv',
  'session_id,seq,t_received_client,t_display_client,offset_ms');
const writeSession = csv('sessions.csv',
  'session_id,platform,mechanism,network,rep,n_events,interval_ms,t_start,t_end,duration_ms,' +
  'requests,messages,reconnects,events_received,offset_ms,rtt_ms');

/** @type {Map<string, any>} */
const sessions = new Map();

const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
  'Access-Control-Allow-Headers': 'content-type',
};

function json(res, status, body) {
  res.writeHead(status, { ...cors, 'Content-Type': 'application/json' });
  res.end(JSON.stringify(body));
}

function readBody(req) {
  return new Promise((resolve) => {
    let data = '';
    req.on('data', (c) => (data += c));
    req.on('end', () => {
      try { resolve(JSON.parse(data || '{}')); } catch { resolve({}); }
    });
  });
}

const delayFor = (s) => (s.network === 'seluler' ? SELULER_DELAY_MS : 0);
const later = (ms, fn) => (ms > 0 ? setTimeout(fn, ms) : fn());

/** Pola jumlah penonton yang tetap (dapat diulang) untuk kejadian ke-i. */
const viewersAt = (i) => 10 + ((i * 7) % 23);

function startGenerator(s) {
  s.startAt = Date.now() + LEAD_MS;
  for (let i = 1; i <= s.nEvents; i++) {
    const target = s.startAt + (i - 1) * s.intervalMs;
    const timer = setTimeout(() => emit(s, i), Math.max(0, target - Date.now()));
    s.timers.push(timer);
  }
}

function emit(s, seq) {
  const ev = {
    seq,
    t_event: Date.now(),
    type: seq === 1 ? 'live_dimulai' : seq === s.nEvents ? 'live_berakhir' : 'penonton',
    title: 'Sesi uji MyStreaming',
    viewers: viewersAt(seq),
  };
  s.events.push(ev);
  writeEvent([s.id, seq, ev.t_event]);
  const payload = JSON.stringify(ev);
  const d = delayFor(s);
  for (const r of s.sse) {
    s.messages++;
    later(d, () => r.write(`data: ${payload}\n\n`));
  }
  for (const ws of s.ws) {
    s.messages++;
    later(d, () => ws.readyState === 1 && ws.send(payload));
  }
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host}`);
  if (req.method === 'OPTIONS') { res.writeHead(204, cors); return res.end(); }

  if (url.pathname === '/time') return json(res, 200, { t: Date.now() });

  if (url.pathname === '/session/start' && req.method === 'POST') {
    const b = await readBody(req);
    const s = {
      id: randomUUID(),
      created: Date.now(),
      platform: String(b.platform || 'unknown'),
      mechanism: String(b.mechanism || 'unknown'),
      network: b.network === 'seluler' ? 'seluler' : 'normal',
      rep: Number(b.rep || 0),
      nEvents: Math.min(Math.max(Number(b.events || 100), 1), 1000),
      intervalMs: Math.min(Math.max(Number(b.interval_ms || 600), 100), 60000),
      offsetMs: Number(b.offset_ms || 0),
      rttMs: Number(b.rtt_ms || 0),
      events: [], sse: new Set(), ws: new Set(), timers: [],
      requests: 0, messages: 0, reconnects: 0, connections: 0,
    };
    sessions.set(s.id, s);
    startGenerator(s);
    return json(res, 200, { id: s.id, start_at: s.startAt, events: s.nEvents, interval_ms: s.intervalMs });
  }

  const s = sessions.get(url.searchParams.get('session') || '');

  if (url.pathname === '/poll') {
    if (!s) return json(res, 404, { message: 'sesi tidak ada' });
    s.requests++;
    const after = Number(url.searchParams.get('after') || 0);
    const events = s.events.filter((e) => e.seq > after);
    return later(delayFor(s), () => json(res, 200, { events }));
  }

  if (url.pathname === '/sse') {
    if (!s) return json(res, 404, { message: 'sesi tidak ada' });
    s.requests++;
    if (s.connections++ > 0) s.reconnects++;
    res.writeHead(200, {
      ...cors,
      'Content-Type': 'text/event-stream',
      'Cache-Control': 'no-cache',
      Connection: 'keep-alive',
    });
    res.write(': tersambung\n\n');
    s.sse.add(res);
    req.on('close', () => s.sse.delete(res));
    return;
  }

  if (url.pathname === '/log' && req.method === 'POST') {
    const b = await readBody(req);
    const ls = sessions.get(b.session);
    if (!ls) return json(res, 404, { message: 'sesi tidak ada' });
    for (const d of b.displays || []) {
      writeDisplay([ls.id, d.seq, d.t_received, d.t_display, ls.offsetMs]);
    }
    ls.received = (b.displays || []).length;
    return json(res, 200, { ok: true });
  }

  if (url.pathname === '/session/end' && req.method === 'POST') {
    const b = await readBody(req);
    const es = sessions.get(b.session);
    if (!es) return json(res, 404, { message: 'sesi tidak ada' });
    es.timers.forEach(clearTimeout);
    for (const r of es.sse) r.end();
    for (const ws of es.ws) ws.close();
    const tEnd = Date.now();
    writeSession([es.id, es.platform, es.mechanism, es.network, es.rep, es.nEvents, es.intervalMs,
      es.created, tEnd, tEnd - es.created, es.requests, es.messages, es.reconnects,
      es.received ?? 0, es.offsetMs, es.rttMs]);
    sessions.delete(es.id);
    return json(res, 200, { requests: es.requests, messages: es.messages, received: es.received ?? 0 });
  }

  json(res, 404, { message: 'rute tidak ditemukan' });
});

const wss = new WebSocketServer({ noServer: true });
server.on('upgrade', (req, socket, head) => {
  const url = new URL(req.url, `http://${req.headers.host}`);
  const s = sessions.get(url.searchParams.get('session') || '');
  if (url.pathname !== '/ws' || !s) return socket.destroy();
  wss.handleUpgrade(req, socket, head, (ws) => {
    s.requests++;
    if (s.connections++ > 0) s.reconnects++;
    s.ws.add(ws);
    ws.on('close', () => s.ws.delete(ws));
  });
});

server.listen(PORT, '0.0.0.0', () => {
  const ips = Object.values(os.networkInterfaces()).flat()
    .filter((i) => i && i.family === 'IPv4' && !i.internal).map((i) => i.address);
  console.log(`Server uji MyStreaming berjalan di port ${PORT}`);
  console.log(`Alamat untuk HP (Wi-Fi yang sama): ${ips.map((ip) => `http://${ip}:${PORT}`).join('  ')}`);
  console.log(`Hasil CSV: ${OUT}`);
});
