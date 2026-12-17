import 'package:byte/core/models.dart';
import 'package:byte/core/streams.dart';
import 'package:byte/core/web_stream_fallback.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const item = Item(
    kind: ItemKind.song,
    id: 'abc',
    title: 'Gehra Hua',
    artists: [ArtistRef('Arijit Singh', '1')],
    durationSec: 362,
  );
  final results = <Map>[
    {
      'name': 'Some Other Song',
      'primaryArtists': 'Someone Else',
      'duration': '200',
      'downloadUrl': [
        {'quality': '320kbps', 'link': 'https://aac.saavncdn.com/x_320.mp4'}
      ],
    },
    {
      'name': 'Gehra Hua (From &quot;Dhurandhar&quot;)',
      'primaryArtists': 'Arijit Singh, Shashwat Sachdev',
      'duration': '362',
      'downloadUrl': [
        {'quality': '96kbps', 'link': 'https://aac.saavncdn.com/y_96.mp4'},
        {'quality': '160kbps', 'link': 'https://aac.saavncdn.com/y_160.mp4'},
        {'quality': '320kbps', 'link': 'https://aac.saavncdn.com/y_320.mp4'},
      ],
    },
  ];

  test('picks the matching song at the asked quality', () {
    expect(WebStreamFallback.pickMatch(item, results, AudioQuality.high).toString(), 'https://aac.saavncdn.com/y_320.mp4');
    expect(WebStreamFallback.pickMatch(item, results, AudioQuality.low).toString(), 'https://aac.saavncdn.com/y_96.mp4');
  });

  test('no confident match returns null', () {
    expect(WebStreamFallback.pickMatch(item, [results.first], AudioQuality.high), isNull);
  });
}
