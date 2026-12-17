import 'package:byte/song.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('DES stream URL decryption', () {
    // Real encrypted_media_url captured from the JioSaavn search API.
    const encrypted =
        'ID2ieOjCrwfgWvL5sXl4B1ImC5QfbsDyj4ZDyRkajGN2q4KeBCxtREh4spXbqfrBgV8FtvB9QO2H160XU/sCaBw7tS9a8Gtq';
    const song = Song(
      id: 'test',
      title: 'Test',
      artist: 'Tester',
      album: '',
      image: '',
      durationSeconds: 100,
      encryptedUrl: encrypted,
    );

    test('decrypts to a saavncdn mp4 URL', () {
      final url = song.streamUrl(96);
      expect(url, startsWith('https://aac.saavncdn.com/'));
      expect(url, endsWith('_96.mp4'));
    });

    test('quality suffix swaps correctly', () {
      expect(song.streamUrl(160), endsWith('_160.mp4'));
      expect(song.streamUrl(320), endsWith('_320.mp4'));
    });

    test('invalid encrypted data returns empty, never crashes', () {
      const bad = Song(
        id: 'x',
        title: '',
        artist: '',
        album: '',
        image: '',
        durationSeconds: 0,
        encryptedUrl: 'not-base64!!!',
      );
      expect(bad.streamUrl(96), isEmpty);
    });
  });

  group('API parsing', () {
    test('parses a search result item', () {
      final song = Song.fromApi({
        'id': 'abc123',
        'title': 'Tum Hi Ho',
        'subtitle': 'Arijit Singh',
        'image': 'https://c.saavncdn.com/123/cover-150x150.jpg',
        'more_info': {
          'album': 'Aashiqui 2',
          'duration': '261',
          'encrypted_media_url': 'xyz',
          'artistMap': {
            'primary_artists': [
              {'name': 'Arijit Singh'},
            ],
          },
        },
      });
      expect(song.id, 'abc123');
      expect(song.title, 'Tum Hi Ho');
      expect(song.artist, 'Arijit Singh');
      expect(song.durationSeconds, 261);
      expect(song.image, contains('500x500'));
    });

    test('missing fields do not crash', () {
      final song = Song.fromApi({'id': 'only-id'});
      expect(song.title, isEmpty);
      expect(song.durationSeconds, 0);
      expect(song.encryptedUrl, isEmpty);
    });

    test('json round-trip keeps local path', () {
      const song = Song(
        id: '1',
        title: 'T',
        artist: 'A',
        album: '',
        image: '',
        durationSeconds: 10,
        encryptedUrl: '',
        localPath: '/tmp/a.mp4',
      );
      final back = Song.fromJson(song.toJson());
      expect(back.localPath, '/tmp/a.mp4');
      expect(back.title, 'T');
    });
  });
}
