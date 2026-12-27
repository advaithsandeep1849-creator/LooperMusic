import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/features/library/domain/models/models.dart';
import 'package:looper_player/features/online/data/online_api.dart';
import 'package:looper_player/features/online/data/parsers.dart';
import 'package:looper_player/features/online/presentation/online_providers.dart';

import 'connect_runtime.dart';

/// Songs in the chat travel as a plain YouTube Music link. Whoever shows it
/// looks up the title, artist and artwork, so a link somebody typed or pasted
/// gets the same preview as one shared from a song's menu.

final _songLink = RegExp(
  r'(?:https?://)?(?:(?:www|m|music)\.)?'
  r'(?:youtube\.com/(?:watch\?(?:[^\s#]*&)?v=|shorts/|live/)|youtu\.be/)'
  r'([\w-]{11})(?![\w-])[^\s]*',
  caseSensitive: false,
);

/// The first song link in [text]: its video, and what is written around it.
({String videoId, String rest})? findSongLink(String text) {
  final match = _songLink.firstMatch(text);
  if (match == null) return null;
  return (
    videoId: match[1]!,
    rest: '${text.substring(0, match.start)}${text.substring(match.end)}'
        .trim(),
  );
}

/// The song behind a link; null when online is off or it can't be found, and
/// the link then stays a link. Only a found song is remembered.
final songLinkProvider = FutureProvider.autoDispose.family<OnlineSong?, String>(
  (ref, videoId) async {
    if (!ref.watch(onlineActiveProvider)) return null;
    try {
      final song = await OnlineApi.details(
        videoId,
      ).timeout(const Duration(seconds: 15));
      if (song != null && ref.mounted) ref.keepAlive();
      return song;
    } catch (error) {
      LoggerHelper.write('Chat: no preview for a link', error);
      return null;
    }
  },
);

/// Sends [song]'s link to the Connect chat; false when nobody is connected.
/// Online songs only: a file on this phone has no link.
Future<bool> shareSongInChat(Song song) async =>
    await ConnectRuntime.instance.room.sendMessage(
      'https://music.youtube.com/watch?v=${song.videoId!}',
    ) !=
    null;
