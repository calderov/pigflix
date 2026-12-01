import 'dart:js_interop';

import 'package:web/web.dart' as web;

// Same approach as fullscreen_control_web.dart's own _findVideoElement
// (there's only ever one <video> on the player screen) — duplicated here
// rather than shared, since it's a one-liner and that one is private to
// its own file.
web.HTMLVideoElement? _findVideoElement() {
  return web.document.querySelector('video') as web.HTMLVideoElement?;
}

/// Appends [vttContent] as a <track> on the page's current native <video>
/// element, labeled [label] with language [langCode] for srclang. Returns
/// the blob: URL it created for the track's src — the caller should revoke
/// it with [revokeTrackUrl] once the track is no longer needed (e.g. on
/// player dispose) — or null if there's no video element to attach to.
///
/// Deliberately never marks the track "default": subtitles should start
/// off here just like they do on web/Linux's own overlay-based picker.
String? attachVttSubtitleTrack({
  required String vttContent,
  required String label,
  required String langCode,
}) {
  final video = _findVideoElement();
  if (video == null) return null;

  final blob = web.Blob(
    [vttContent.toJS].toJS,
    web.BlobPropertyBag(type: 'text/vtt'),
  );
  final url = web.URL.createObjectURL(blob);

  final track = web.HTMLTrackElement()
    ..kind = 'subtitles'
    ..src = url
    ..srclang = langCode
    ..label = label;
  video.appendChild(track);

  return url;
}

void revokeTrackUrl(String url) {
  web.URL.revokeObjectURL(url);
}
