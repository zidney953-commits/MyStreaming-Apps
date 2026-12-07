import 'dart:async';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

/// SSE di web: memakai EventSource bawaan peramban.
Stream<String> sseConnect(Uri url) {
  web.EventSource? es;
  late StreamController<String> c;
  c = StreamController<String>(
    onListen: () {
      es = web.EventSource(url.toString());
      es!.onmessage = ((web.MessageEvent e) {
        final data = e.data;
        if (data != null) c.add((data as JSString).toDart);
      }).toJS;
    },
    onCancel: () => es?.close(),
  );
  return c.stream;
}
