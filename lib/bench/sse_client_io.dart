import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// SSE di Android/desktop: membaca respons HTTP yang mengalir per baris.
Stream<String> sseConnect(Uri url) {
  final client = HttpClient();
  late StreamController<String> c;
  StreamSubscription<String>? sub;
  c = StreamController<String>(
    onListen: () async {
      try {
        final req = await client.getUrl(url);
        req.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
        final res = await req.close();
        sub = res
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen(
              (line) {
                if (line.startsWith('data:')) c.add(line.substring(5).trim());
              },
              onError: c.addError,
              onDone: c.close,
            );
      } catch (e) {
        c.addError(e);
      }
    },
    onCancel: () async {
      await sub?.cancel();
      client.close(force: true);
    },
  );
  return c.stream;
}
