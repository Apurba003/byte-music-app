// © 2026 Apurba Laskar
// Web update check (2.0.32): an iOS PWA page can sit suspended for days
// running old code. On resume and every 5 minutes, ask version.json
// (no-store) what build is live; if it moved past the build this page
// first saw, flag it so the shell can offer a refresh pill. Never
// reloads by itself — a playing song is never cut.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:http/http.dart' as http;

import 'reload_stub.dart' if (dart.library.js_interop) 'reload_web.dart'
    as reload;

class UpdateCheck {
  static final ready = ValueNotifier<bool>(false);
  static int? _baseline;
  static Timer? _timer;
  static AppLifecycleListener? _life;

  static void start() {
    if (!kIsWeb || _timer != null || _life != null) return;
    unawaited(check());
    _timer = Timer.periodic(const Duration(minutes: 5), (_) => check());
    _life = AppLifecycleListener(onResume: () => unawaited(check()));
  }

  static Future<void> check({http.Client? client}) async {
    if (!kIsWeb && client == null) return;
    try {
      final c = client ?? http.Client();
      final res = await c
          .get(Uri.parse('version.json?t=${DateTime.now().millisecondsSinceEpoch}'),
              headers: {'Cache-Control': 'no-store'})
          .timeout(const Duration(seconds: 6));
      if (res.statusCode != 200) return;
      final build = int.tryParse(
          '${(jsonDecode(res.body) as Map)['build_number'] ?? ''}');
      if (build == null) return;
      if (_baseline == null) {
        _baseline = build;
      } else if (build > _baseline!) {
        ready.value = true;
      }
    } catch (_) {}
  }

  static void refresh() => reload.reloadPage();

  @visibleForTesting
  static void debugReset() {
    _baseline = null;
    ready.value = false;
  }
}
