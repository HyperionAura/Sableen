import 'dart:js_interop';

import 'package:web/web.dart' as web;

/// The Chrome checks start in the catalog. Use the startup player's actual
/// accessibility action once per page, including after a reload or offline boot.
void main() {
  void enterCatalog(
    JSArray<web.MutationRecord> _,
    web.MutationObserver observer,
  ) {
    final buttons = web.document.querySelectorAll('[role="button"]');
    for (var i = 0; i < buttons.length; i++) {
      final button = buttons.item(i) as web.HTMLElement;
      final label = button.getAttribute('aria-label') ?? button.textContent;
      if (label != '剧场' && label != '劇場') continue;
      observer.disconnect();
      button.click();
      return;
    }
  }

  web.MutationObserver(enterCatalog.toJS).observe(
    web.document,
    web.MutationObserverInit(childList: true, subtree: true),
  );
}
