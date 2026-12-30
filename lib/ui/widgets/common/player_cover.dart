import 'dart:ui';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:looper_player/features/library/domain/models/models.dart';
import 'package:looper_player/features/online/data/online_downloader.dart';
import 'package:looper_player/ui/widgets/common/optimized_image.dart';
import 'package:looper_player/ui/widgets/common/song_artwork.dart';

/// The Now Playing cover: the whole picture, at full resolution.
///
/// Lists keep the 544 px thumbnail, which looked soft stretched to ~1000 px
/// here. The picture is contained, never cropped; where its shape differs
/// from the box (16:9 video frame, tall immersive art) a blurred copy fills
/// the rest.
class PlayerCover extends StatelessWidget {
  const PlayerCover({
    super.key,
    required this.song,
    required this.cacheWidth,
    this.placeholder,
  });

  final Song song;
  final int cacheWidth;
  final Widget? placeholder;

  /// Bigger copies of an online cover to try, best first; empty when there
  /// is nothing better than [art].
  static List<String> largeUrls(String path, String? art) {
    if (art == null || !art.startsWith('http')) return const [];
    final id = path.startsWith('yt:') ? path.substring(3) : null;
    if (id == null && !art.contains('googleusercontent.com')) return const [];
    return coverCandidates(id ?? '', art).where((u) => u != art).toList();
  }

  @override
  Widget build(BuildContext context) {
    final small = SongArtworkImage(
      song: song,
      fit: BoxFit.contain,
      cacheWidth: cacheWidth,
      placeholder: placeholder,
    );
    // ponytail: a video without maxresdefault asks for it again each time
    // its bytes aren't cached; remember the 404s if that shows up in use.
    Widget large(List<String> urls) => urls.isEmpty
        ? small
        : CachedNetworkImage(
            imageUrl: urls.first,
            cacheKey: artCacheKey(urls.first),
            cacheManager: artCacheManager,
            fit: BoxFit.contain,
            memCacheWidth: cacheWidth,
            placeholder: (_, _) => small,
            errorWidget: (_, _, _) => large(urls.sublist(1)),
          );
    final picture = large(largeUrls(song.path, song.artPath));

    return LayoutBuilder(
      builder: (context, box) {
        final tall = box.maxHeight > box.maxWidth * 1.05;
        final square = !tall && box.maxWidth <= box.maxHeight * 1.05;
        // Album art is square: in a square box it needs no backdrop (a live
        // blur, redone every frame). Only a video frame (ytimg) is 16:9.
        if (square && !(song.artPath?.contains('ytimg.com') ?? false)) {
          return picture;
        }
        return ClipRect(
          child: Stack(
            fit: StackFit.expand,
            children: [
              RepaintBoundary(
                child: ImageFiltered(
                  imageFilter: ImageFilter.blur(
                    sigmaX: 24,
                    sigmaY: 24,
                    tileMode: TileMode.clamp,
                  ),
                  child: SongArtworkImage(song: song, cacheWidth: 64),
                ),
              ),
              if (tall)
                // Centred square, where the player's morph art lands; its
                // top and bottom melt into the backdrop.
                Center(
                  child: AspectRatio(
                    aspectRatio: 1,
                    child: ShaderMask(
                      blendMode: BlendMode.dstIn,
                      shaderCallback: (rect) => const LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Colors.transparent,
                          Colors.black,
                          Colors.black,
                          Colors.transparent,
                        ],
                        stops: [0, 0.08, 0.92, 1],
                      ).createShader(rect),
                      child: picture,
                    ),
                  ),
                )
              else
                picture,
            ],
          ),
        );
      },
    );
  }
}
