// Live catalogue check (manual, not CI): same recording under two
// titles resolves to one match identity; a different song differs.
import 'package:byte/core/models.dart';
import 'package:byte/core/streams.dart';
import 'package:byte/core/web_stream_fallback.dart';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

class _Proxy extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final c = super.createHttpClient(context);
    final p = Platform.environment['https_proxy'] ?? '';
    if (p.isNotEmpty) {
      final u = Uri.parse(p);
      c.findProxy = (_) => 'PROXY ${u.host}:${u.port}';
      if (u.userInfo.isNotEmpty) {
        final parts = u.userInfo.split(':');
        c.addProxyCredentials(u.host, u.port, '',
            HttpClientBasicCredentials(Uri.decodeComponent(parts[0]),
                parts.length > 1 ? Uri.decodeComponent(parts[1]) : ''));
      }
    }
    return c;
  }
}

Item s(String id, String title, int sec) => Item(
      kind: ItemKind.song,
      id: id,
      title: title,
      artists: const [ArtistRef('Arijit Singh')],
      durationSec: sec,
    );

void main() {
  test('live catalogue match identity', () async {
    HttpOverrides.global = _Proxy();
    final fb = WebStreamFallback();
    final a = s('liveAAAAAA1', 'Kesariya', 268);
    final same = s('liveBBBBBB2', 'Kesariya (From "Brahmastra")', 268);
    final b = s('liveCCCCCC3', 'Tum Hi Ho', 262);
    for (final it in [a, same, b]) {
      final url = await fb.urlFor(it, AudioQuality.normal);
      // ignore: avoid_print
      print('${it.title} -> match=${fb.matchIdFor(it.id)} url=$url');
      expect(url, isNotNull);
    }
    expect(fb.matchIdFor(a.id), fb.matchIdFor(same.id),
        reason: 'same recording, one identity');
    expect(fb.matchIdFor(b.id), isNot(fb.matchIdFor(a.id)));
  }, timeout: const Timeout(Duration(seconds: 90)), skip: 'flutter_test mocks HttpClient; verified via curl catalogue check 19 Dec');
}
