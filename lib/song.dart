import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

/// One song returned by the JioSaavn web API.
class Song {
  final String id;
  final String title;
  final String artist;
  final String album;
  final String image;
  final int durationSeconds;

  /// DES-encrypted media URL from the API (`encrypted_media_url`).
  final String encryptedUrl;

  /// Local file path for downloaded / on-device songs (offline play).
  final String? localPath;

  /// Direct stream URL (web API gives ready downloadUrl links).
  /// Quality fallback swaps the _320/_160/_96 suffix.
  final String? directUrl;

  const Song({
    required this.id,
    required this.title,
    required this.artist,
    required this.album,
    required this.image,
    required this.durationSeconds,
    required this.encryptedUrl,
    this.localPath,
    this.directUrl,
  });

  Song copyWith({String? localPath, String? directUrl}) => Song(
    id: id,
    title: title,
    artist: artist,
    album: album,
    image: image,
    durationSeconds: durationSeconds,
    encryptedUrl: encryptedUrl,
    localPath: localPath ?? this.localPath,
    directUrl: directUrl ?? this.directUrl,
  );

  bool get hasStream =>
      encryptedUrl.isNotEmpty || (directUrl?.isNotEmpty ?? false);

  static String cleanText(String? value) => _clean(value);

  static String _clean(String? value) {
    if (value == null) return '';
    return value
        .replaceAll('&quot;', '"')
        .replaceAll('&#039;', "'")
        .replaceAll('&amp;', '&')
        .trim();
  }

  factory Song.fromApi(Map<String, dynamic> json) {
    final moreInfo =
        (json['more_info'] as Map?)?.cast<String, dynamic>() ??
        <String, dynamic>{};
    String artist = _clean(json['subtitle'] as String?);
    final artistMap = (moreInfo['artistMap'] as Map?)?.cast<String, dynamic>();
    final primary = artistMap?['primary_artists'] as List?;
    if (primary != null && primary.isNotEmpty) {
      artist = primary
          .map((a) => _clean((a as Map)['name'] as String?))
          .where((n) => n.isNotEmpty)
          .join(', ');
    }
    var image = (json['image'] as String?) ?? '';
    image = image.replaceAll('150x150', '500x500');
    return Song(
      id: (json['id'] as String?) ?? '',
      title: _clean(json['title'] as String?),
      artist: artist,
      album: _clean(moreInfo['album'] as String?),
      image: image,
      durationSeconds:
          int.tryParse((moreInfo['duration'] ?? '0').toString()) ?? 0,
      encryptedUrl: (moreInfo['encrypted_media_url'] as String?) ?? '',
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'artist': artist,
    'album': album,
    'image': image,
    'durationSeconds': durationSeconds,
    'encryptedUrl': encryptedUrl,
    'localPath': localPath,
    'directUrl': directUrl,
  };

  factory Song.fromJson(Map<String, dynamic> json) => Song(
    id: (json['id'] as String?) ?? '',
    title: (json['title'] as String?) ?? '',
    artist: (json['artist'] as String?) ?? '',
    album: (json['album'] as String?) ?? '',
    image: (json['image'] as String?) ?? '',
    durationSeconds: (json['durationSeconds'] as num?)?.toInt() ?? 0,
    encryptedUrl: (json['encryptedUrl'] as String?) ?? '',
    localPath: json['localPath'] as String?,
    directUrl: json['directUrl'] as String?,
  );

  /// Decrypts the media URL and returns it at the requested quality.
  ///
  /// JioSaavn encrypts the stream URL with single DES (ECB, PKCS padding)
  /// using the well-known key `38346591`. The decrypted URL ends in
  /// `_96.mp4`; swapping the suffix gives 160/320 kbps variants.
  String streamUrl(int qualityKbps) {
    if (directUrl != null && directUrl!.isNotEmpty) {
      return directUrl!.replaceFirst(
        RegExp(r'_(12|48|96|160|320)\.mp4'),
        '_$qualityKbps.mp4',
      );
    }
    final decrypted = _desDecrypt(encryptedUrl);
    if (decrypted.isEmpty) return '';
    return decrypted.replaceFirst(
      RegExp(r'_(96|160|320)\.mp4'),
      '_$qualityKbps.mp4',
    );
  }

  static String _desDecrypt(String base64Cipher) {
    try {
      final cipherBytes = base64.decode(base64Cipher);
      // Single DES == Triple-DES EDE with the same key three times.
      final key = Uint8List.fromList(utf8.encode('383465913834659138346591'));
      final engine = ECBBlockCipher(DESedeEngine())
        ..init(false, KeyParameter(key));
      final out = Uint8List(cipherBytes.length);
      for (var i = 0; i + 8 <= cipherBytes.length; i += 8) {
        engine.processBlock(cipherBytes, i, out, i);
      }
      if (out.isEmpty) return '';
      final pad = out.last;
      final end = (pad > 0 && pad <= 8) ? out.length - pad : out.length;
      return utf8.decode(out.sublist(0, end));
    } catch (_) {
      return '';
    }
  }
}
