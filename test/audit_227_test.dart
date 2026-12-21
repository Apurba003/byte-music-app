import 'dart:io';

import 'package:byte/core/models.dart';
import 'package:byte/data/cloud_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

import 'cloud_sync_test.dart' show Device, MemServer;

/// 2.0.27 Spotify Connect: A active device par gaana bajta hai,
/// B sirf remote hai — B par awaaz kabhi nahi, B se next/pause/song
/// change A par hota hai, transfer par hi B bajta hai aur A band.
void main() {
  var n = 100;
  late MemServer server;
  var t = 5000000;
  int clock() => t += 1000;

  setUpAll(() {
    Hive.init(Directory.systemTemp.createTempSync('byte_connect_').path);
  });
  setUp(() => server = MemServer());

  Future<(Device, Device)> two() async {
    n++;
    return (await Device.make(server, 'ca$n', clock: clock), await Device.make(server, 'cb$n', clock: clock));
  }

  test('A active, B controller silent: next/pause/song change A par, echo nahi', () async {
    final (a, b) = await two();
    await a.signIn();
    await b.signIn();
    final songs = [for (var i = 0; i < 3; i++) Item(kind: ItemKind.song, id: 'c$i', title: 'C$i')];

    // A par gaana chala: A active ban gaya.
    await a.sync.notePlaying(songs, 0, Duration.zero, playing: true, immediate: true);
    await a.sync.syncNow();
    await b.settle();
    expect(a.sync.isActiveDevice, isTrue);
    expect(b.sync.isController, isTrue, reason: 'B sirf remote hai');
    expect(b.sync.activeDeviceId.value, a.sync.deviceId);
    expect(b.sync.remoteNow.value!.item!.id, 'c0');
    // Devices list dono ko dikhti hai.
    expect(b.sync.devices.value.map((d) => d.id), containsAll([a.sync.deviceId, b.sync.deviceId]));

    // B controller hai: uska notePlaying kuch publish nahi karta,
    // A ka gaana B ki wajah se nahi badalta/band nahi hota.
    await b.sync.notePlaying(songs, 2, Duration.zero, playing: false, immediate: true);
    await b.sync.syncNow();
    await a.settle();
    expect(a.sync.isActiveDevice, isTrue);
    expect(a.sync.remoteNow.value, isNull, reason: 'B ne kuch bajaya hi nahi');

    // B se commands: pause, phir song change — A par apply hote hain.
    final gotA = <String>[];
    final gotB = <String>[];
    a.sync.onConnectCommand = (cmd) => gotA.add('${cmd.action}:${cmd.index}');
    b.sync.onConnectCommand = (cmd) => gotB.add(cmd.action);
    await b.sync.sendCommand(a.sync.deviceId, 'pause');
    await b.sync.syncNow();
    await a.settle();
    await b.sync.sendCommand(a.sync.deviceId, 'play_items', items: songs, index: 1);
    await b.sync.syncNow();
    await a.settle();
    expect(gotA, ['pause:0', 'play_items:1']);
    expect(gotB, isEmpty, reason: 'command echo controller par wapas nahi');

    // A naya gaana bajata hai: B ka view badalta hai, B active nahi banta.
    await a.sync.notePlaying(songs, 1, const Duration(seconds: 3), playing: true, immediate: true);
    await a.sync.syncNow();
    await b.settle();
    expect(b.sync.remoteNow.value!.item!.id, 'c1');
    expect(b.sync.isController, isTrue);

    // Wahi command dobara pull: dobara apply nahi.
    await a.settle();
    expect(gotA.length, 2);
  });

  test('transfer B par: B active, A controller; purana active band command', () async {
    final (a, b) = await two();
    await a.signIn();
    await b.signIn();
    final songs = [for (var i = 0; i < 2; i++) Item(kind: ItemKind.song, id: 't$i', title: 'T$i')];
    await a.sync.notePlaying(songs, 0, const Duration(seconds: 10), playing: true, immediate: true);
    await a.sync.syncNow();
    await b.settle();
    expect(b.sync.isController, isTrue);

    // "Is device par bajao" (B): B claim karta hai, A ko pause jaata hai.
    final gotA = <String>[];
    a.sync.onConnectCommand = (cmd) => gotA.add(cmd.action);
    await b.sync.claimActive();
    await b.sync.sendCommand(a.sync.deviceId, 'pause');
    await b.sync.syncNow();
    await a.settle();
    expect(b.sync.isActiveDevice, isTrue);
    expect(a.sync.isController, isTrue, reason: 'A ab sirf remote hai');
    expect(gotA, ['pause']);

    // Ab B bajata hai, A ka view badalta hai, A publish nahi kar sakta.
    await b.sync.notePlaying(songs, 1, Duration.zero, playing: true, immediate: true);
    await b.sync.syncNow();
    await a.settle();
    expect(a.sync.remoteNow.value!.item!.id, 't1');
    await a.sync.notePlaying(songs, 0, Duration.zero, playing: false, immediate: true);
    await a.sync.syncNow();
    await b.settle();
    expect(b.sync.isActiveDevice, isTrue, reason: 'controller active ko nahi hatata');
  });

  test('active device offline: presence stale, takeover claim kaam karta hai', () async {
    final (a, b) = await two();
    await a.signIn();
    await b.signIn();
    final songs = [Item(kind: ItemKind.song, id: 'o0', title: 'O0')];
    await a.sync.notePlaying(songs, 0, Duration.zero, playing: true, immediate: true);
    await a.sync.syncNow();
    await b.settle();
    expect(b.sync.activeOnline, isTrue);
    t += 120000; // A gayab: heartbeat band
    expect(b.sync.activeOnline, isFalse);
    // B yaha gaana chalaye toh active ban sakta hai (offline active).
    await b.sync.notePlaying(songs, 0, Duration.zero, playing: true, immediate: true);
    expect(b.sync.isActiveDevice, isTrue);
  });
}
