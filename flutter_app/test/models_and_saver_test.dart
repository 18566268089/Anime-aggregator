import 'package:anime_aggregator/core/file_saver.dart';
import 'package:anime_aggregator/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('UnifiedPost JSON round-trip and URL resolution', () {
    final json = {
      'uid': 'danbooru:12345',
      'source': 'danbooru',
      'nativeId': '12345',
      'postUrl': 'https://danbooru.donmai.us/posts/12345',
      'rating': 'questionable',
      'width': 1600,
      'height': 2400,
      'fileExt': 'png',
      'md5': 'abcdef',
      'thumbUrl': '/api/v1/proxy/image?kind=thumb&sig=abc',
      'sampleUrl': '/api/v1/proxy/image?kind=sample&sig=def',
      'originalUrl': '/api/v1/proxy/image?kind=original&sig=ghi',
      'tags': ['1girl', 'hatsune_miku'],
      'artists': ['miku_artist'],
      'score': 99,
      'createdAt': '2026-01-01T12:00:00Z',
      'altSources': [
        {
          'source': 'gelbooru',
          'postUrl': 'https://gelbooru.com/index.php?id=99',
          'originalUrl': 'https://img.gelbooru.com/99.png',
        },
      ],
      'aiTagged': false,
    };

    final post = UnifiedPost.fromJson(json);
    expect(post.uid, 'danbooru:12345');
    expect(post.rating, ContentRating.questionable);
    expect(post.rating.shouldBlurInMixed, isTrue);
    expect(post.altSources.length, 1);
    expect(
      post.resolveUrl('http://192.168.1.107:8000/', post.thumbUrl),
      'http://192.168.1.107:8000/api/v1/proxy/image?kind=thumb&sig=abc',
    );
  });

  test('Windows template save path sanitizes unsafe chars', () {
    final post = UnifiedPost(
      uid: 'yandere:777',
      source: 'yandere',
      nativeId: '777',
      postUrl: 'https://yande.re/post/show/777',
      rating: ContentRating.general,
      width: 1920,
      height: 1080,
      fileExt: 'png',
      thumbUrl: '/t',
      sampleUrl: '/s',
      originalUrl: '/o',
      tags: const ['scenery'],
      artists: const ['artist:name/bad?'],
      score: 12,
      createdAt: DateTime.utc(2026, 1, 1),
      altSources: const [],
      aiTagged: false,
    );

    final out = renderWindowsSavePath(
      post,
      r'D:\AnimeGallery',
      '{rating}/{artist}/{source}_{id}.{ext}',
    );
    expect(out, contains('general'));
    expect(out, contains('yandere_777.png'));
    expect(out, isNot(contains('?')));
  });
}
