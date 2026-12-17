class BrowserVideo {
  void attach(int viewId) {}
  bool get hasError => false;
  void prepare({required bool prefetched}) {}
}

bool get inPictureInPicture => false;
bool? get inFullscreen => null;
void Function() onFullscreenChange(void Function() update) => () {};
bool? get supportsPictureInPicture => false;
Future<bool> enterPictureInPicture() async => false;
void Function() onExitPictureInPicture(void Function() update) => () {};
