import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';

import '../theme/app_theme.dart';
import 'sse_client.dart';

/// Mekanisme pembaruan yang dibandingkan pada penelitian.
const benchMechanisms = ['poll1', 'poll5', 'poll15', 'sse', 'ws'];

String mechanismLabel(String m) => switch (m) {
  'poll1' => 'Polling 1 s',
  'poll5' => 'Polling 5 s',
  'poll15' => 'Polling 15 s',
  'sse' => 'SSE',
  'ws' => 'WebSocket',
  _ => m,
};

/// Aplikasi mandiri untuk mode uji kinerja di web (?bench=1).
class BenchApp extends StatelessWidget {
  final Map<String, String> params;
  const BenchApp({super.key, this.params = const {}});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'MyStreaming – Uji Kinerja',
    debugShowCheckedModeBanner: false,
    theme: AppTheme.dark,
    home: BenchPage(params: params),
  );
}

/// Halaman uji kinerja: menjalankan sesi uji secara berurutan (acak),
/// mencatat waktu tampil tiap kejadian setelah frame dirender, lalu
/// mengirim log ke server uji.
class BenchPage extends StatefulWidget {
  final Map<String, String> params;
  const BenchPage({super.key, this.params = const {}});

  @override
  State<BenchPage> createState() => _BenchPageState();
}

class _BenchPageState extends State<BenchPage> {
  late final _server = TextEditingController(
    text:
        widget.params['server'] ??
        (kIsWeb ? 'http://localhost:4000' : 'http://192.168.1.10:4000'),
  );
  late final _reps = TextEditingController(text: widget.params['reps'] ?? '10');
  late final _events = TextEditingController(
    text: widget.params['events'] ?? '100',
  );
  late final _interval = TextEditingController(
    text: widget.params['interval'] ?? '600',
  );
  late String _network = widget.params['network'] ?? 'normal';

  /// Platform yang dicatat: web, android (ponsel), atau tablet (sisi
  /// terpendek layar >= 600 dp).
  late final String _platform = widget.params['platform'] ?? _detectPlatform();

  static String _detectPlatform() {
    if (kIsWeb) return 'web';
    final view = WidgetsBinding.instance.platformDispatcher.views.first;
    final size = view.physicalSize / view.devicePixelRatio;
    return size.shortestSide >= 600 ? 'tablet' : 'android';
  }

  bool _running = false;
  bool _stop = false;
  int _done = 0;
  int _total = 0;
  String _current = '';
  Map<String, dynamic>? _last;
  final _log = <String>[];

  @override
  void initState() {
    super.initState();
    if (widget.params['autostart'] == '1') {
      WidgetsBinding.instance.addPostFrameCallback((_) => _runAll());
    }
  }

  Uri _u(String path, [Map<String, String>? q]) =>
      Uri.parse('${_server.text.trim()}$path').replace(queryParameters: q);

  int get _now => DateTime.now().millisecondsSinceEpoch;

  /// Offset jam (server − klien) dengan algoritma Cristian: diambil dari
  /// pertukaran dengan RTT terkecil di antara 5 percobaan.
  Future<(int, int)> _measureOffset() async {
    var best = (0, 1 << 30);
    for (var i = 0; i < 5; i++) {
      final t0 = _now;
      final res = await http.get(_u('/time'));
      final t1 = _now;
      final ts = (jsonDecode(res.body)['t'] as num).toInt();
      final rtt = t1 - t0;
      if (rtt < best.$2) best = (ts - (t0 + t1) ~/ 2, rtt);
    }
    return best;
  }

  Future<void> _runAll() async {
    final reps = int.tryParse(_reps.text) ?? 10;
    final order =
        [
          for (final m in benchMechanisms)
            for (var r = 1; r <= reps; r++) (m, r),
        ]..shuffle(
          Random(
            int.tryParse(widget.params['seed'] ?? '') ??
                (_network == 'seluler' ? 43 : 42),
          ),
        );
    setState(() {
      _running = true;
      _stop = false;
      _done = 0;
      _total = order.length;
      _log.clear();
    });
    for (final (m, r) in order) {
      if (_stop) break;
      try {
        final summary = await _runSession(m, r);
        _log.insert(0, summary);
      } catch (e) {
        _log.insert(0, '${mechanismLabel(m)} #$r GAGAL: $e');
      }
      setState(() => _done++);
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    setState(() {
      _running = false;
      _current = _stop ? 'Dihentikan.' : 'Selesai: $_done sesi.';
    });
    debugPrint('BENCH_DONE $_done');
  }

  Future<String> _runSession(String mech, int rep) async {
    setState(() => _current = '${mechanismLabel(mech)} • ulangan $rep');
    final (offset, rtt) = await _measureOffset();
    final start =
        jsonDecode(
              (await http.post(
                _u('/session/start'),
                headers: {'content-type': 'application/json'},
                body: jsonEncode({
                  'platform': _platform,
                  'mechanism': mech,
                  'network': _network,
                  'rep': rep,
                  'events': int.tryParse(_events.text) ?? 100,
                  'interval_ms': int.tryParse(_interval.text) ?? 600,
                  'offset_ms': offset,
                  'rtt_ms': rtt,
                }),
              )).body,
            )
            as Map<String, dynamic>;
    final id = start['id'] as String;
    final n = (start['events'] as num).toInt();
    final interval = (start['interval_ms'] as num).toInt();
    final pollSec = switch (mech) {
      'poll1' => 1,
      'poll5' => 5,
      'poll15' => 15,
      _ => 0,
    };
    // Batas tunggu (jam klien): kejadian terakhir + satu interval polling + 5 s.
    final deadline =
        (start['start_at'] as num).toInt() -
        offset +
        (n - 1) * interval +
        pollSec * 1000 +
        5000;

    final seen = <int>{};
    final displays = <Map<String, int>>[];
    final latencies = <int>[];
    final done = Completer<void>();

    void handle(List<Map<String, dynamic>> events) {
      final fresh = events
          .where((e) => seen.add((e['seq'] as num).toInt()))
          .toList();
      if (fresh.isEmpty) return;
      final tRecv = _now;
      setState(() => _last = fresh.last);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final tDisp = _now;
        for (final e in fresh) {
          displays.add({
            'seq': (e['seq'] as num).toInt(),
            't_received': tRecv,
            't_display': tDisp,
          });
          latencies.add(tDisp + offset - (e['t_event'] as num).toInt());
        }
        if (seen.length >= n && !done.isCompleted) done.complete();
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    }

    Timer? timer;
    StreamSubscription<dynamic>? sub;
    WebSocketChannel? channel;
    var after = 0;
    var inFlight = false;

    Future<void> poll() async {
      if (inFlight) return;
      inFlight = true;
      try {
        final res = await http.get(
          _u('/poll', {'session': id, 'after': '$after'}),
        );
        final list = (jsonDecode(res.body)['events'] as List)
            .cast<Map<String, dynamic>>();
        if (list.isNotEmpty) {
          after = list.map((e) => (e['seq'] as num).toInt()).reduce(max);
          handle(list);
        }
      } finally {
        inFlight = false;
      }
    }

    if (pollSec > 0) {
      unawaited(poll());
      timer = Timer.periodic(Duration(seconds: pollSec), (_) => poll());
    } else if (mech == 'sse') {
      sub = sseConnect(
        _u('/sse', {'session': id}),
      ).listen((data) => handle([jsonDecode(data) as Map<String, dynamic>]));
    } else {
      final ws = _u(
        '/ws',
        {'session': id},
      ).replace(scheme: _server.text.trim().startsWith('https') ? 'wss' : 'ws');
      channel = WebSocketChannel.connect(ws);
      sub = channel.stream.listen(
        (msg) => handle([jsonDecode(msg as String) as Map<String, dynamic>]),
      );
    }

    final wait = deadline - _now;
    await done.future.timeout(
      Duration(milliseconds: wait > 0 ? wait : 1),
      onTimeout: () {},
    );
    timer?.cancel();
    await sub?.cancel();
    await channel?.sink.close();

    await http.post(
      _u('/log'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({'session': id, 'displays': displays}),
    );
    final end =
        jsonDecode(
              (await http.post(
                _u('/session/end'),
                headers: {'content-type': 'application/json'},
                body: jsonEncode({'session': id}),
              )).body,
            )
            as Map<String, dynamic>;

    latencies.sort();
    final median = latencies.isEmpty ? 0 : latencies[latencies.length ~/ 2];
    return '${mechanismLabel(mech)} #$rep: ${seen.length}/$n kejadian, '
        'median $median ms, ${end['requests']} permintaan';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final last = _last;
    return Scaffold(
      appBar: AppBar(title: const Text('Uji Kinerja (Penelitian)')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            'Mode ini dipakai untuk penelitian latensi dan kuota. Jalankan server uji '
            '(bench/server.js) di laptop, lalu isi alamatnya di bawah.',
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _server,
            enabled: !_running,
            decoration: const InputDecoration(labelText: 'Alamat server uji'),
          ),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _reps,
                  enabled: !_running,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: 'Ulangan'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _events,
                  enabled: !_running,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: 'Kejadian/sesi'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _interval,
                  enabled: !_running,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: 'Interval (ms)'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'normal', label: Text('Jaringan normal')),
              ButtonSegment(value: 'seluler', label: Text('Emulasi seluler')),
            ],
            selected: {_network},
            onSelectionChanged: _running
                ? null
                : (v) => setState(() => _network = v.first),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: _running ? () => setState(() => _stop = true) : _runAll,
            icon: Icon(
              _running ? Icons.stop_rounded : Icons.play_arrow_rounded,
            ),
            label: Text(
              _running ? 'Hentikan setelah sesi ini' : 'Mulai uji ($_platform)',
            ),
          ),
          const SizedBox(height: 16),
          if (_total > 0) LinearProgressIndicator(value: _done / _total),
          const SizedBox(height: 8),
          Text(
            '$_current  ($_done/$_total sesi)',
            style: theme.textTheme.bodyMedium,
          ),
          const SizedBox(height: 12),
          // Kartu status live yang diperbarui setiap kejadian (diukur waktu tampilnya).
          Card(
            child: ListTile(
              leading: const Icon(Icons.sensors_rounded, color: AppColors.live),
              title: Text(
                last == null ? 'Menunggu kejadian…' : '${last['title']}',
              ),
              subtitle: Text(
                last == null
                    ? '-'
                    : 'Kejadian #${last['seq']} • ${last['type']} • ${last['viewers']} penonton',
              ),
            ),
          ),
          const SizedBox(height: 8),
          for (final l in _log.take(30))
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Text(l, style: theme.textTheme.bodySmall),
            ),
        ],
      ),
    );
  }
}
