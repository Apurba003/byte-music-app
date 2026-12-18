// Byte © 2026 Apurba Laskar
/// Not a browser: Android/iOS lock screens go through audio_service.
class MediaSessionBridge {
  MediaSessionBridge._();
  static void Function(String action, double? seekSeconds)? onAction;
  static bool get hidden => false;
  static void install() {}

  /// Queued lock-screen actions not yet consumed (web only).
  static List<({String action, double? seek})> drain() => const [];
  static void update({
    required String title,
    required String artist,
    required String album,
    String? artwork,
    required bool playing,
    required double positionSeconds,
    required double durationSeconds,
    required double rate,
  }) {}
}
