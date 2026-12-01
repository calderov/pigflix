// No-op outside the iOS web path that actually calls this, kept only so
// this file compiles identically to subtitle_track_control_web.dart.
String? attachVttSubtitleTrack({
  required String vttContent,
  required String label,
  required String langCode,
}) =>
    null;

void revokeTrackUrl(String url) {}
