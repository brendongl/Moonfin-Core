// 2400060: the on-device F4 failure (t2-report section 3) and the missing
// player Server Route button (section 4) shared one root cause. Items opened
// from Search, the media bar and library views are stamped with the item
// JSON's own Emby `ServerId`, which `SipflixServers.defForRef` did not
// recognise, so Delta's HD-only policy and the route button were skipped.
//
// The fixture is Superman (2025) exactly as Delta returned it on 2026-11-02
// (item 380207, ServerId 02582a0dd60c4ec2a5ae8989a2b7a6d9), which defaulted
// to the 3D WEBDL-2160p version on the Onn 4K.
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/sipflix/sipflix_4k_policy.dart';
import 'package:moonfin/sipflix/sipflix_servers.dart';
import 'package:moonfin/ui/screens/detail/item_detail_screen.dart'
    show selectedMediaSourceForItem;

const _deltaEmbyServerId = '02582a0dd60c4ec2a5ae8989a2b7a6d9';
const _alphaEmbyServerId = '0ad3808b494044e8ac4706a765eef403';

Map<String, dynamic> _src(
  String id,
  String name,
  int size,
  int width,
  int height,
  String codec,
) => {
  'Id': id,
  'Name': name,
  'Size': size,
  'Container': 'mkv',
  'MediaStreams': [
    {'Type': 'Video', 'Codec': codec, 'Width': width, 'Height': height},
    {'Type': 'Audio', 'Codec': 'truehd'},
  ],
};

List<Map<String, dynamic>> _superman2025() => [
  _src(
    'mediasource_380207',
    '3D [WEBDL-2160p 8-bit h265 EAC3 Atmos 5.1]',
    7898192037,
    3840,
    1080,
    'hevc',
  ),
  _src(
    'mediasource_414214',
    '[Remux-2160p HEVC DV HDR10PLUS 10-bit TrueHD Atmos 7.1]-FraMeSToR',
    64277035246,
    3840,
    2160,
    'hevc',
  ),
  _src(
    'mediasource_616054',
    '[Remux-2160p HEVC DV HDR10PLUS 10-bit TrueHD Atmos 7.1]-FraMeSToR',
    64277035246,
    3840,
    2160,
    'hevc',
  ),
  _src(
    'mediasource_1153945',
    '[Remux-1080p 8-bit AVC TrueHD Atmos 7.1]-CiNEPHiLES',
    26057070584,
    1920,
    1080,
    'h264',
  ),
];

AggregatedItem _item(String serverId) => AggregatedItem(
  id: '380207',
  serverId: serverId,
  rawData: {
    'Id': '380207',
    'Name': 'Superman',
    'Type': 'Movie',
    'ServerId': _deltaEmbyServerId,
    'MediaSources': _superman2025(),
  },
);

void main() {
  tearDown(() => SipflixServers.activeServerRef = null);

  group('server identity', () {
    test('Emby/Jellyfin ServerId resolves to its server', () {
      expect(SipflixServers.defForRef(_deltaEmbyServerId)?.key, 'emby2');
      expect(
        SipflixServers.defForRef(_deltaEmbyServerId.toUpperCase())?.key,
        'emby2',
      );
      expect(SipflixServers.defForRef(_alphaEmbyServerId)?.key, 'AlphaV2');
      expect(
        SipflixServers.defForRef('b2d9e6c912375adda6875dae547ece33')?.key,
        'dumb',
      );
      expect(SipflixServers.defForRef('deadbeef'), isNull);
      expect(SipflixServers.defForRef(''), isNull);
    });

    test('every Delta reference form is Delta', () {
      for (final ref in [
        SipflixServers.delta.recordId,
        _deltaEmbyServerId,
        'https://emby2.n2.d-crypt.io',
        'https://emby2.n2.d-crypt.io/',
        'https://emby.cdn2.d-crypt.io',
      ]) {
        expect(Sipflix4kPolicy.isDelta(ref), isTrue, reason: ref);
      }
      expect(Sipflix4kPolicy.isDelta(_alphaEmbyServerId), isFalse);
    });

    test('an unplaceable stamp falls back to the signed-in server', () {
      expect(Sipflix4kPolicy.isDelta(''), isFalse);
      SipflixServers.activeServerRef = () => SipflixServers.delta.recordId;
      expect(Sipflix4kPolicy.isDelta(''), isTrue);
      expect(Sipflix4kPolicy.isDelta(null), isTrue);
      expect(Sipflix4kPolicy.isDelta('some-unknown-id'), isTrue);
      // A known server in the stamp always wins over the active one.
      expect(Sipflix4kPolicy.isDelta(_alphaEmbyServerId), isFalse);
      // Seerr placeholders are never a media server.
      expect(SipflixServers.defForItemRef('seerr'), isNull);
    });
  });

  group('Superman (2025) on Delta, opened from Search (on-device shape)', () {
    test('only the 1080p version is offered, and it is the default', () {
      for (final cannotPlay4k in [false, true]) {
        final selectable = Sipflix4kPolicy.selectableSources(
          _superman2025(),
          cannotPlay4k: cannotPlay4k,
          serverRef: _deltaEmbyServerId,
        );
        expect(selectable.map((s) => s['Id']), ['mediasource_1153945']);
        expect(
          Sipflix4kPolicy.defaultSource(
            _superman2025(),
            cannotPlay4k: cannotPlay4k,
            serverRef: _deltaEmbyServerId,
          )?['Id'],
          'mediasource_1153945',
        );
      }
    });

    test('detail choke point ignores a stale 4K selection', () {
      final item = _item(_deltaEmbyServerId);
      expect(
        selectedMediaSourceForItem(item, null)?['Id'],
        'mediasource_1153945',
      );
      expect(
        selectedMediaSourceForItem(item, 'mediasource_414214')?['Id'],
        'mediasource_1153945',
      );
      expect(
        Sipflix4kPolicy.effectiveSourceId(
          item.mediaSources,
          'mediasource_380207',
          serverRef: item.serverId,
        ),
        'mediasource_1153945',
      );
    });

    test('playback refuses a 4K version on Delta', () {
      expect(
        Sipflix4kPolicy.sourceRefusal(
          _item(_deltaEmbyServerId),
          const [],
          'mediasource_414214',
        ),
        Sipflix4kPolicy.deltaHdOnlyMessage,
      );
      expect(
        Sipflix4kPolicy.sourceRefusal(
          _item(_deltaEmbyServerId),
          const [],
          'mediasource_1153945',
        ),
        isNull,
      );
    });
  });

  group('3D versions are never the default', () {
    test('AlphaV2 on a 4K box skips the smaller 3D file', () {
      expect(
        Sipflix4kPolicy.defaultSource(
          _superman2025(),
          cannotPlay4k: false,
          serverRef: _alphaEmbyServerId,
        )?['Id'],
        'mediasource_1153945',
      );
    });

    test('a 3D-only title still has a default', () {
      final only3d = [_superman2025().first];
      expect(
        Sipflix4kPolicy.defaultSource(
          only3d,
          cannotPlay4k: false,
          serverRef: _alphaEmbyServerId,
        )?['Id'],
        'mediasource_380207',
      );
    });

    test('3D detection', () {
      expect(Sipflix4kPolicy.is3dSource({'Video3DFormat': 'HalfSideBySide'}),
          isTrue);
      expect(Sipflix4kPolicy.is3dSource({'Name': 'Avatar.2009.1080p.HSBS'}),
          isTrue);
      expect(Sipflix4kPolicy.is3dSource({'Name': '3D [WEBDL-1080p]'}), isTrue);
      expect(
        Sipflix4kPolicy.is3dSource({'Name': '[Remux-1080p AVC]-CiNEPHiLES'}),
        isFalse,
      );
      expect(Sipflix4kPolicy.is3dSource({'Name': 'Couple 3Dimension'}),
          isFalse);
    });
  });
}
