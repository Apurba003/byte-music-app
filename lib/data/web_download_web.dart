// Byte © 2026 Apurba Laskar
// Web: hand a song file to the browser as a normal download (anchor with
// a download filename). The file is cross-origin, so the browser saves it
// under its own name where it ignores the suggested one — either way the
// song lands in the browser Downloads.
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

bool triggerBrowserDownload(Uri url, String filename) {
  try {
    final doc = globalContext.getProperty<JSObject>('document'.toJS);
    final a = doc.callMethod<JSObject>('createElement'.toJS, 'a'.toJS);
    a.setProperty('href'.toJS, url.toString().toJS);
    a.setProperty('download'.toJS, filename.toJS);
    a.setProperty('rel'.toJS, 'noopener'.toJS);
    a.setProperty('target'.toJS, '_blank'.toJS);
    final body = doc.getProperty<JSObject?>('body'.toJS);
    body?.callMethod<JSAny?>('appendChild'.toJS, a);
    a.callMethod<JSAny?>('click'.toJS);
    a.callMethod<JSAny?>('remove'.toJS);
    return true;
  } catch (_) {
    return false;
  }
}
