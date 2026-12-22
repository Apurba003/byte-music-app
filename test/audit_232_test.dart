// © 2026 Apurba Laskar
// 2.0.32: web DES 64-bit int bug (JS par decrypt null) + update check.
import 'dart:convert';

import 'package:byte/core/update_check.dart';
import 'package:byte/core/web_stream_fallback.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('DES decrypt live vector (BigInt, web-safe)', () {
    expect(
        WebStreamFallback.decryptSaavnUrl(
            'ID2ieOjCrwfgWvL5sXl4B1ImC5QfbsDy2OMy0Al1JJLhletVTnyQUx0HK1gM4xqOYP/ddTUN5Ob4JN2ue353SBw7tS9a8Gtq'),
        'https://aac.saavncdn.com/868/dd764763d2659f968486b9134fc8a7a2_96.mp4');
  });

  test('update check: baseline ke baad naya build mile toh ready', () async {
    UpdateCheck.debugReset();
    var build = 232;
    final client = MockClient((req) async {
      expect(req.headers['Cache-Control'], 'no-store');
      return http.Response(jsonEncode({'build_number': '$build'}), 200);
    });
    await UpdateCheck.check(client: client);
    expect(UpdateCheck.ready.value, isFalse);
    build = 233;
    await UpdateCheck.check(client: client);
    expect(UpdateCheck.ready.value, isTrue);
    UpdateCheck.debugReset();
  });
}
