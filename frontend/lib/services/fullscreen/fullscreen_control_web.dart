import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:web/web.dart' as web;

// iOS WebKit (all browsers there run on it — Apple requires it, so this
// applies to Firefox/Chrome-on-iOS too, not just Safari) never implemented
// the standard Fullscreen API (`Element.requestFullscreen`) used below for
// everyone else. It only supports fullscreen on an actual <video> element,
// via this non-standard set of members — confirmed against Apple's own
// WebKit IDL source (opensource.apple.com/source/WebCore/.../
// HTMLVideoElement.idl) rather than guessed, since `package:web` doesn't
// expose them. Matches the fallback web.dev's own guidance recommends.
extension _WebKitVideoFullscreen on web.HTMLVideoElement {
  external bool get webkitDisplayingFullscreen;
  external void webkitEnterFullscreen();
  external void webkitExitFullscreen();
}

bool get _isIOS => defaultTargetPlatform == TargetPlatform.iOS;

// The video_player_web plugin renders an actual <video> element for
// playback (see video_player_web's own source) — there's only ever one on
// this app's player screen, so it's found by tag rather than needing its
// internal (not publicly exposed) element id. Re-queried on every call
// rather than cached, since Chewie can recreate the element across plays.
web.HTMLVideoElement? _findVideoElement() {
  return web.document.querySelector('video') as web.HTMLVideoElement?;
}

Future<bool> isFullscreenActive() async {
  if (_isIOS) return _findVideoElement()?.webkitDisplayingFullscreen ?? false;
  return web.document.fullscreenElement != null;
}

void requestFullscreen() {
  if (_isIOS) {
    _findVideoElement()?.webkitEnterFullscreen();
    return;
  }
  web.document.documentElement?.requestFullscreen();
}

void toggleFullscreen() {
  if (_isIOS) {
    final video = _findVideoElement();
    if (video == null) return;
    if (video.webkitDisplayingFullscreen) {
      video.webkitExitFullscreen();
    } else {
      video.webkitEnterFullscreen();
    }
    return;
  }
  if (web.document.fullscreenElement != null) {
    web.document.exitFullscreen();
  } else {
    web.document.documentElement?.requestFullscreen();
  }
}

void exitFullscreenIfActive() {
  if (_isIOS) {
    final video = _findVideoElement();
    if (video != null && video.webkitDisplayingFullscreen) {
      video.webkitExitFullscreen();
    }
    return;
  }
  if (web.document.fullscreenElement != null) {
    web.document.exitFullscreen();
  }
}
