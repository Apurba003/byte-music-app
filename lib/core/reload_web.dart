// © 2026 Apurba Laskar
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

void reloadPage() {
  globalContext
      .getProperty<JSObject>('location'.toJS)
      .callMethod<JSAny?>('reload'.toJS);
}
