import 'dart:async';
import 'dart:math';

import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/features/microg/data/account_auth.dart';
import 'package:looper_player/features/online/data/innertube.dart';

/// Mirrors activity on online songs to the signed-in YouTube Music account:
/// plays into its history, hearts into its likes. Nothing is sent when
/// signed out or with "Use my account" off.
abstract final class YtmActivity {
  static const _tag = 'YtmActivity';
  static final _random = Random();

  /// Heart on/off -> the song's Like on YouTube Music.
  static Future<void> like(String videoId, bool liked) async {
    if ((await AccountAuth.instance.headers()).isEmpty) return;
    try {
      await InnerTube.instance.music(liked ? 'like/like' : 'like/removelike', {
        'target': {'videoId': videoId},
      });
    } catch (e) {
      LoggerHelper.write('$_tag: like $videoId failed', e);
    }
  }

  /// A play -> the account's history, the way the web player does it: a
  /// signed-in WEB_REMIX /player call for the song's playbackTracking, then a
  /// GET of its videostats playback URL.
  static Future<void> report(String videoId) async {
    final auth = await AccountAuth.instance.headers();
    if (auth.isEmpty) return;
    try {
      final body = await InnerTube.instance.music('player', {
        'videoId': videoId,
      }, automatic: true);
      final tracking = body['playbackTracking'] as Map?;
      final base =
          (tracking?['videostatsPlaybackUrl'] as Map?)?['baseUrl'] as String?;
      if (base == null) {
        final status = (body['playabilityStatus'] as Map?)?['status'];
        LoggerHelper.write('$_tag: no playbackTracking for $videoId ($status)');
        return;
      }
      final uri = Uri.parse(base);
      final url = uri.replace(
        queryParameters: {
          ...uri.queryParameters,
          'ver': '2',
          'c': 'WEB_REMIX',
          'cpn': _cpn(),
        },
      );
      final res = await InnerTube.instance.client
          .get(
            url,
            headers: {'User-Agent': InnerTubeClients.browserUa, ...auth},
          )
          .timeout(const Duration(seconds: 10));
      LoggerHelper.write('$_tag: $videoId -> HTTP ${res.statusCode}');
    } catch (e) {
      LoggerHelper.write('$_tag: $videoId failed', e);
    }
  }

  // Client playback nonce: 16 chars from the URL-safe base64 alphabet.
  static String _cpn() {
    const abc =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
    return String.fromCharCodes(
      List.generate(16, (_) => abc.codeUnitAt(_random.nextInt(abc.length))),
    );
  }
}
