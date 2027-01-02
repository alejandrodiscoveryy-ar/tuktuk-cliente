import 'dart:convert';
import 'dart:js_interop';

@JS('tuktukApplyCustomerBrand')
external void _apply(JSString json);

void applyCustomerBrandToWeb(Map<String, String> assets) {
  try {
    _apply(jsonEncode(assets).toJS);
  } catch (_) {
    // A stale web shell or disabled Storage must not interrupt booking.
  }
}
