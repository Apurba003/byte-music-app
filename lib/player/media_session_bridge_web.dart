// Byte © 2026 Apurba Laskar
// Web: Byte's own Media Session bridge (the JS half lives in
// web/index.html as window.__byteMediaSession). audio_service_web also
// writes the session, but only the control that matches the moment
// (play XOR pause), with speed 0 while a song loads — on iPhone Safari
// that reads as "paused" and the lock-screen session dies, so the next
// song never starts in the background (Apu's video, 18 Dec). This bridge
// always registers play/pause/next/prev/seek, keeps metadata + position
// state fresh, and forwards lock-screen taps and visibility changes.
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

class MediaSessionBridge {
  MediaSessionBridge._();
  static void Function(String action, double? seekSeconds)? onAction;
  static bool _installed = false;

  static JSObject? get _js {
    try {
      return globalContext.getProperty<JSObject?>('__byteMediaSession'.toJS);
    } catch (_) {
      return null;
    }
  }

  static bool get hidden {
    try {
      final doc = globalContext.getProperty<JSObject?>('document'.toJS);
      return doc?.getProperty<JSBoolean?>('hidden'.toJS)?.toDart ?? false;
    } catch (_) {
      return false;
    }
  }

  static void install() {
    if (_installed) return;
    _installed = true;
    try {
      // JS lock-screen / visibility events land here.
      globalContext.setProperty(
        '__byteMediaAction'.toJS,
        ((JSString action, JSAny? seek) {
          final s = seek?.isA<JSNumber>() == true
              ? (seek as JSNumber).toDartDouble
              : null;
          onAction?.call(action.toDart, s);
        }).toJS,
      );
      _js?.callMethod<JSAny?>('install'.toJS);
    } catch (_) {}
  }

  static void update({
    required String title,
    required String artist,
    required String album,
    String? artwork,
    required bool playing,
    required double positionSeconds,
    required double durationSeconds,
    required double rate,
  }) {
    try {
      install();
      _js?.callMethodVarArgs<JSAny?>('update'.toJS, [
        title.toJS,
        artist.toJS,
        album.toJS,
        (artwork ?? '').toJS,
        playing.toJS,
        positionSeconds.toJS,
        durationSeconds.toJS,
        rate.toJS,
      ]);
    } catch (_) {}
  }
}
