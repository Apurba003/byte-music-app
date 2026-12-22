// Byte © 2026 Apurba Laskar
// Web: download a song file through the browser. The stream is
// cross-origin, where an anchor's `download` attribute is ignored (it
// just opens a tab and Download All falsely reported success). Fetch
// the bytes (the catalogue CDN sends CORS *), make a same-origin blob
// URL, and click that — a real save with the right filename. Only
// report success after the fetch actually landed.
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

Future<bool> triggerBrowserDownload(Uri url, String filename) async {
  try {
    final fetch = globalContext.getProperty<JSFunction>('fetch'.toJS);
    // Timeout: a hung CDN fetch used to leave the download queue
    // running forever, blocking every later download.
    final resp = await (fetch.callAsFunction(null, url.toString().toJS)
            as JSPromise<JSObject>)
        .toDart
        .timeout(const Duration(seconds: 60));
    final ok = resp.getProperty<JSBoolean?>('ok'.toJS)?.toDart ?? false;
    if (!ok) return false;
    final blob = await resp
        .callMethod<JSPromise<JSObject>>('blob'.toJS)
        .toDart
        .timeout(const Duration(seconds: 120));
    // Sanity: an HTML error page must not be saved as .m4a "done".
    final size = blob.getProperty<JSNumber?>('size'.toJS)?.toDartDouble ?? 0;
    final type = blob.getProperty<JSString?>('type'.toJS)?.toDart ?? '';
    // 2.0.28: 100 KB floor failed short songs/intros forever; an HTML
    // error page is still refused by type, tiny audio now saves.
    if (size < 10000 || type.contains('text/html')) return false;
    final urlApi = globalContext.getProperty<JSObject>('URL'.toJS);
    final objectUrl =
        urlApi.callMethod<JSString>('createObjectURL'.toJS, blob).toDart;
    final doc = globalContext.getProperty<JSObject>('document'.toJS);
    final a = doc.callMethod<JSObject>('createElement'.toJS, 'a'.toJS);
    a.setProperty('href'.toJS, objectUrl.toJS);
    a.setProperty('download'.toJS, filename.toJS);
    a.setProperty('rel'.toJS, 'noopener'.toJS);
    final body = doc.getProperty<JSObject?>('body'.toJS);
    body?.callMethod<JSAny?>('appendChild'.toJS, a);
    a.callMethod<JSAny?>('click'.toJS);
    a.callMethod<JSAny?>('remove'.toJS);
    Future<void>.delayed(const Duration(seconds: 30), () {
      try {
        urlApi.callMethod<JSAny?>('revokeObjectURL'.toJS, objectUrl.toJS);
      } catch (_) {}
    });
    return true;
  } catch (_) {
    return false;
  }
}
