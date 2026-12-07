/// Klien Server-Sent Events lintas platform (Android/desktop & web).
library;

export 'sse_client_stub.dart'
    if (dart.library.io) 'sse_client_io.dart'
    if (dart.library.js_interop) 'sse_client_web.dart';
