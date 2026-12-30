<p align="center">
  <img src="assets/branding/readme_logo_fade.webp" width="110" height="110" alt="Looper Music" />
</p>

<p align="center">
  <b>Looper Music: lossless FLAC, high-quality streaming, and real word-synced lyrics — built for Android.</b>
  <br />
  Play your local collection and stream from YouTube Music with 13 player styles, 12 lyrics styles, animated artwork, and zero ads.
</p>

<p align="center">
  <img height="20" src="https://img.shields.io/badge/Platform-Android%2010%2B-3DDC84?style=flat-square&logo=android&logoColor=white" />
  <img height="20" src="https://img.shields.io/github/v/release/devvlooper/LooperMusic?style=flat-square&color=000000" />
  <img height="20" src="https://img.shields.io/github/downloads/devvlooper/LooperMusic/total?style=flat-square&label=Downloads&color=blue&labelColor=000000&logo=github" />
  <img height="20" src="https://img.shields.io/github/stars/devvlooper/LooperMusic?style=flat-square&color=000000" />
  <img height="20" src="https://img.shields.io/badge/license-GPL--3.0-green?style=flat-square" />
</p>

<p align="center">
  <a href="https://looper-player.web.app/"><img height="26" src="https://img.shields.io/badge/Website-looper--000000?style=for-the-badge&logo=firefoxbrowser&logoColor=white" alt="Website" /></a>
  <a href="https://t.me/looperPlayer"><img height="26" src="https://img.shields.io/badge/Telegram-26A5E4?style=for-the-badge&logo=telegram&logoColor=white" alt="Telegram" /></a>
  <a href="https://discord.gg/9nFHhg94wn"><img height="26" src="https://img.shields.io/badge/Discord-5865F2?style=for-the-badge&logo=discord&logoColor=white" alt="Discord" /></a>
  <a href="https://ko-fi.com/sthrnilshaaa"><img height="26" src="https://img.shields.io/badge/Ko--fi-Support-FF5E5B?style=for-the-badge&logo=ko-fi&logoColor=white" alt="Ko-fi" /></a>
</p>

<p align="center">
  <a href="#features">Features</a> •
  <a href="#online">Online streaming</a> •
  <a href="#screenshots">Screenshots</a> •
  <a href="#videos">Videos</a> •
  <a href="#installation">Install</a> •
  <a href="#tech-stack">Built with</a> •
  <a href="#contributing">Contributing</a> •
  <a href="#contributors">Credits</a> •
  <a href="#contact">Contact</a>
</p>

<p align="center">
  <img src="media/banner2.jpg" width="100%" alt="Looper Music" />
</p>

<p align="center">
  <img src="media/showcase.gif" width="100%" alt="Looper Music showcase" />
</p>

> **Looking for a pure offline player?** Check out **[LooperPlayer](https://github.com/sthrnilshaaa/looper)** — the offline-only version of this app.

---

## What is Looper Music?

Looper Music is an **Android-only** music player that plays the music files you already own, and, when you want it to, streams from YouTube Music too. Point it at a folder and it builds a library you can browse by song, album, artist, genre or folder. Turn on online music and the same Home screen gains search, personalised shelves, mixes and stations, with online and local songs sharing one queue, one player and one lyrics page.

We started it because we wanted a player that makes the album art the centre of the screen. The player, the lyrics page and the accents across the app all pick up the colours of the current cover.

There are no ads and no subscription. Your library stays on your device. Online mode is **off by default**; the app goes online only for lyrics, update checks, and the streaming features you switch on. (If you want a strictly offline build without online streaming at all, see **[LooperPlayer](https://github.com/sthrnilshaaa/looper)**.)

<a id="features"></a>
## Features

<img src="media/output.gif" align="right" width="170" alt="Word-synced lyrics" />

- **Lossless FLAC & Hi-Res Audio.** Full support for FLAC, WAV, ALAC, Opus, AAC, MP3 and more — with live codec, bitrate and sample-rate inspection, built-in spectrogram / FLAC quality check, and smart Wi-Fi vs. Bluetooth routing.
- **High-Quality Streaming.** Stream from YouTube Music and custom audio sources (including FLAC-capable sources), with separate Wi-Fi and mobile data quality controls, instant caching, and tagged `.m4a` offline downloads.
- **Real Word-Synced Lyrics (12 Styles).** Word-by-word karaoke and line-by-line highlighting from 18 online sources (`lrc.red`, LyricsPlus, AMLL, LRCLIB, Musixmatch and more) or local `.lrc` / embedded tags. Tap any line to seek, adjust timing offset, and switch between 12 styles (*Classic, Arc, Spatial, Vinyl, Editorial, Karaoke, Poster, OLED, M3, Timeline, Zen, Big Type*).
- **13 Player Styles & Dynamic Themes.** Switch live between 13 Now Playing layouts (*Vista, Immersive, Fullbleed, Disc, Card, M3 Wavy/Scallop/Clover/Burst, Classic* and more) with colours pulled straight from the album art, or pick your own theme and font.
- **Animated Artwork.** Apple Music style motion covers and artist banners for tracks that have them, with a strict matcher so the wrong video never plays over your song.
- **18-Band Equalizer with AutoEQ.** Drag the curve to shape your sound (±20 dB per band) with per-song presets, bass/tilt controls, and built-in headphone correction profiles.
- **Looper Analyze.** Your personal listening report card: time listened, streaks, top songs and artists, busiest day, and genre breakdown.
- **Fast Local + Online Search.** Search by title, artist, album, or a line from the lyrics — local and online results side by side.
- **Smart Queue, Sleep Timer & Resume.** Picks up your exact queue, track, and position on reopen, with time-based or song-count sleep timers.
- **Reorder Home Your Way.** Hold any row on Home to drag it into the order you want.
- **Home-Screen Widgets** on Android in 12 layouts, plus a quick-play shortcut.
- **14 Languages & Backups.** Includes Hindi, Arabic, Japanese, Korean, Chinese and more, plus full export/import backups and self-updating GitHub builds.
- **100% Free, Open Source & Ad-Free.** No ads, no tracking, no subscription.

<br clear="right"/>

<a id="online"></a>
## Online streaming

Switch on **Settings > Network & Internet** and Looper Music streams from YouTube Music next to your local library.

- **Search and play anything.** Songs, albums, artists and playlists, played through the normal queue with the same player, equalizer and lyrics.
- **A Home feed that knows your taste, even signed out.** Guest mode seeds recommendations from the library you already have: quick picks, mixes, stations, moods and genre rows built from what you actually play. Pick your interests once in the taste setup, or keep several taste profiles and switch between them.
- **Sign in for your own YouTube Music.** On Android with microG (or ReVanced GmsCore) your Google account is picked up with no extra prompt. Without it, sign in through a real Google login screen inside the app. Then you get *Listen again*, *Mixed for you*, your likes, playlists, saved albums and subscriptions, synced into Looper's library, and your plays recorded to your YouTube history. Multiple accounts and brand channels are supported.
- **Downloads.** Save online songs as tagged `.m4a` files into a folder you choose. They then behave like any other local track.
- **Plays once, replays without a network.** Every streamed song and its lyrics are cached, so a replay needs no network. Choose streaming and download quality separately for Wi-Fi and mobile data.
- **Mark what you don't want.** "Not interested" removes a song or artist from future recommendations.
- **Honest loading.** Buffering is shown as buffering, not as paused; the seek bar shows the buffered range; failed streams fall back and skip instead of hanging. If YouTube ever stops responding, **Refresh** on the Home header resets the session.

Online mode is compiled into the GitHub build (`github` flavor) and disabled in the Play Store build. YouTube Music is a trademark of Google LLC; Looper Music is not affiliated with Google.

---

<a id="screenshots"></a>
## Screenshots

### Android

<p align="center">
  <img src="media/screenshots/showcase/player/now_playing.png" width="32%" alt="Now Playing" />
  <img src="media/screenshots/showcase/player/lyrics_sync.png" width="32%" alt="Word-Synced Lyrics" />
  <img src="media/screenshots/showcase/main/home.png" width="32%" alt="Home" />
</p>
<p align="center">
  <img src="media/screenshots/showcase/main/search_results.png" width="32%" alt="Search Results" />
  <img src="media/screenshots/showcase/main/library.png" width="32%" alt="Library" />
  <img src="media/screenshots/showcase/account-settings/analyze.png" width="32%" alt="Looper Analyze" />
</p>

<details>
<summary><b>Player Styles (13 Styles)</b></summary>
<br />
<p align="center">
  <img src="media/screenshots/showcase/player-styles/01.png" width="32%" alt="Player Style 1" />
  <img src="media/screenshots/showcase/player-styles/02.png" width="32%" alt="Player Style 2" />
  <img src="media/screenshots/showcase/player-styles/03.png" width="32%" alt="Player Style 3" />
</p>
<p align="center">
  <img src="media/screenshots/showcase/player-styles/04.png" width="32%" alt="Player Style 4" />
  <img src="media/screenshots/showcase/player-styles/05.png" width="32%" alt="Player Style 5" />
  <img src="media/screenshots/showcase/player-styles/06.png" width="32%" alt="Player Style 6" />
</p>
<p align="center">
  <img src="media/screenshots/showcase/player-styles/07.png" width="32%" alt="Player Style 7" />
  <img src="media/screenshots/showcase/player-styles/08.png" width="32%" alt="Player Style 8" />
  <img src="media/screenshots/showcase/player-styles/09.png" width="32%" alt="Player Style 9" />
</p>
<p align="center">
  <img src="media/screenshots/showcase/player-styles/10.png" width="32%" alt="Player Style 10" />
  <img src="media/screenshots/showcase/player-styles/11.png" width="32%" alt="Player Style 11" />
  <img src="media/screenshots/showcase/player-styles/12.png" width="32%" alt="Player Style 12" />
</p>
<p align="center">
  <img src="media/screenshots/showcase/player-styles/13.png" width="32%" alt="Player Style 13" />
  <img src="media/screenshots/showcase/player-styles/picker.png" width="32%" alt="Player Style Picker" />
</p>
</details>

<details>
<summary><b>Lyrics Styles (12 Styles)</b></summary>
<br />
<p align="center">
  <img src="media/screenshots/showcase/lyrics-styles/01.png" width="32%" alt="Lyrics Style 1" />
  <img src="media/screenshots/showcase/lyrics-styles/02.png" width="32%" alt="Lyrics Style 2" />
  <img src="media/screenshots/showcase/lyrics-styles/03.png" width="32%" alt="Lyrics Style 3" />
</p>
<p align="center">
  <img src="media/screenshots/showcase/lyrics-styles/04.png" width="32%" alt="Lyrics Style 4" />
  <img src="media/screenshots/showcase/lyrics-styles/05.png" width="32%" alt="Lyrics Style 5" />
  <img src="media/screenshots/showcase/lyrics-styles/06.png" width="32%" alt="Lyrics Style 6" />
</p>
<p align="center">
  <img src="media/screenshots/showcase/lyrics-styles/07.png" width="32%" alt="Lyrics Style 7" />
  <img src="media/screenshots/showcase/lyrics-styles/08.png" width="32%" alt="Lyrics Style 8" />
  <img src="media/screenshots/showcase/lyrics-styles/09.png" width="32%" alt="Lyrics Style 9" />
</p>
<p align="center">
  <img src="media/screenshots/showcase/lyrics-styles/10.png" width="32%" alt="Lyrics Style 10" />
  <img src="media/screenshots/showcase/lyrics-styles/11.png" width="32%" alt="Lyrics Style 11" />
  <img src="media/screenshots/showcase/lyrics-styles/12.png" width="32%" alt="Lyrics Style 12" />
</p>
</details>

<details>
<summary><b>Player Features &amp; Sheets</b></summary>
<br />
<p align="center">
  <img src="media/screenshots/showcase/player/queue.png" width="32%" alt="Queue" />
  <img src="media/screenshots/showcase/player/stream_info.png" width="32%" alt="Stream Info" />
  <img src="media/screenshots/showcase/player/sleep_timer.png" width="32%" alt="Sleep Timer" />
</p>
<p align="center">
  <img src="media/screenshots/showcase/player/lyrics_fullscreen.png" width="32%" alt="Full-Screen Lyrics" />
  <img src="media/screenshots/showcase/player/player_menu.png" width="32%" alt="Player Menu" />
  <img src="media/screenshots/showcase/player/more_options.png" width="32%" alt="More Options" />
</p>
<p align="center">
  <img src="media/screenshots/showcase/player/about_song.png" width="32%" alt="About Song" />
</p>
</details>

<details>
<summary><b>Home, Search &amp; Library Collections</b></summary>
<br />
<p align="center">
  <img src="media/screenshots/showcase/main/home_sections.png" width="32%" alt="Home Sections" />
  <img src="media/screenshots/showcase/main/search.png" width="32%" alt="Search" />
  <img src="media/screenshots/showcase/main/songs.png" width="32%" alt="Songs" />
</p>
<p align="center">
  <img src="media/screenshots/showcase/library/favorites.png" width="32%" alt="Favorites" />
  <img src="media/screenshots/showcase/library/playlists.png" width="32%" alt="Playlists" />
  <img src="media/screenshots/showcase/library/artists.png" width="32%" alt="Artists" />
</p>
<p align="center">
  <img src="media/screenshots/showcase/library/albums.png" width="32%" alt="Albums" />
  <img src="media/screenshots/showcase/library/album_detail.png" width="32%" alt="Album Detail" />
  <img src="media/screenshots/showcase/library/folders.png" width="32%" alt="Folders" />
</p>
<p align="center">
  <img src="media/screenshots/showcase/library/genres.png" width="32%" alt="Genres" />
  <img src="media/screenshots/showcase/library/downloads.png" width="32%" alt="Downloads" />
</p>
</details>

<details>
<summary><b>Account, About &amp; Settings</b></summary>
<br />
<p align="center">
  <img src="media/screenshots/showcase/account-settings/account.png" width="32%" alt="Account" />
  <img src="media/screenshots/showcase/account-settings/about.png" width="32%" alt="About" />
  <img src="media/screenshots/showcase/account-settings/settings.png" width="32%" alt="Settings" />
</p>
<p align="center">
  <img src="media/screenshots/showcase/account-settings/settings_interface.png" width="32%" alt="Player Interface Settings" />
  <img src="media/screenshots/showcase/account-settings/settings_now_playing.png" width="32%" alt="Now Playing Settings" />
  <img src="media/screenshots/showcase/account-settings/settings_lyrics.png" width="32%" alt="Lyrics Settings" />
</p>
<p align="center">
  <img src="media/screenshots/showcase/account-settings/settings_playback.png" width="32%" alt="Playback &amp; Audio Settings" />
  <img src="media/screenshots/showcase/account-settings/settings_network.png" width="32%" alt="Network &amp; Internet Settings" />
  <img src="media/screenshots/showcase/account-settings/settings_library.png" width="32%" alt="Music Management Settings" />
</p>
<p align="center">
  <img src="media/screenshots/showcase/account-settings/settings_misc.png" width="32%" alt="Miscellaneous Settings" />
</p>
</details>

---

<a id="videos"></a>
## Videos

<table>
  <tr>
    <td align="center" width="33%">
      <a href="https://youtu.be/5oWwNpRnNFQ">
        <img src="https://i.ytimg.com/vi/5oWwNpRnNFQ/hqdefault.jpg" width="100%" alt="Looper 3.0 is here – Looper Music (online) &amp; Looper Player (local)" />
      </a>
      <br />
      <b><a href="https://youtu.be/5oWwNpRnNFQ">Looper 3.0 is here – Looper Music &amp; Looper Player</a></b>
      <br />
      by <a href="https://www.youtube.com/@TechWithNeelshy">Neelesh Suthar</a>
    </td>
    <td align="center" width="33%">
      <a href="https://youtu.be/KnoETY34sgk">
        <img src="https://i.ytimg.com/vi/KnoETY34sgk/hqdefault.jpg" width="100%" alt="10 Mejores APLICACIONES Android 2026 by YouTutosJeff" />
      </a>
      <br />
      <b><a href="https://youtu.be/KnoETY34sgk">10 Mejores APLICACIONES Android 2026</a></b>
      <br />
      by <a href="https://www.youtube.com/@YouTutosJeff">YouTutosJeff</a>
    </td>
    <td align="center" width="33%">
      <a href="https://youtu.be/t8LsCkGY9-4">
        <img src="https://i.ytimg.com/vi/t8LsCkGY9-4/hqdefault.jpg" width="100%" alt="Introducing Looper Music" />
      </a>
      <br />
      <b><a href="https://youtu.be/t8LsCkGY9-4">Introducing Looper Music</a></b>
      <br />
      the official intro, by <a href="https://www.youtube.com/@TechWithNeelshy">Neelesh Suthar</a>
    </td>
  </tr>
</table>

Thank you to everyone who has made a video about Looper. Made one too? Open an [issue](https://github.com/devvlooper/LooperMusic/issues) or message us on [Telegram](https://t.me/looperPlayer) and we'll add it here.

---

<a id="installation"></a>
## Installation

Android is on The GitHub build, with online streaming and the in-app updater, is on the [Releases](https://github.com/devvlooper/LooperMusic/releases) page.

### Android (`.apk`)
Needs Android 10 or newer.
- Download `looper-player-v<version>-<abi>-online-release.apk` for your phone. `arm64-v8a` is right for almost every phone from the last several years; use `armeabi-v7a` for older ones, `x86_64` for emulators, or `universal` if unsure.
- Open it and tap **Install**. Android will ask you to allow installs from your browser or file manager the first time.
- The GitHub build updates itself from inside the app.
- Verify a download against the `SHA256SUMS-v<version>.txt` file attached to each release.

---

<a id="tech-stack"></a>
## Built with

| | |
| :--- | :--- |
| UI | Flutter & Dart |
| State | Riverpod |
| Database | Isar (local, on-device) |
| Playback | mpv, through `mpv_audio_kit` |
| Streaming | YouTube Music via InnerTube, resolved and cached in Dart |
| Account sign-in | microG / GmsCore, or in-app Google login |
| Tags | `metadata_god` and Android MediaStore |

---

<a id="contributing"></a>
## Contributing

Contributions are welcome, whether it's a bug fix, a new feature, a translation or a better screenshot. For anything big, open an [issue](https://github.com/devvlooper/LooperMusic/issues) first so we can talk it through.

### Getting started
1. Fork the repo and create a branch from `main`.
2. Install [Flutter](https://docs.flutter.dev/get-started/install) (Dart 3.11 or newer; releases are built with Flutter 3.47.7).
3. Get the packages. This also generates the translation files:
   ```bash
   flutter pub get
   ```
4. Run it:
   ```bash
   # Use the github flavor for local builds; the play flavor has online mode off
   flutter run --flavor github
   ```
5. If you change a Riverpod provider or an Isar model, regenerate the code:
   ```bash
   dart run build_runner build
   ```
6. Run `flutter analyze` and `flutter test` before you open a pull request, and describe what you changed and how you tested it.

### Translations
All app text lives in `lib/l10n/app_<language>.arb`. To fix a translation, edit that file. To add a new language, copy `app_en.arb` to your language's code and translate the values. Leave the keys and the `{placeholders}` as they are.

### Releasing
Releases are built by the **Build and Release** workflow (manual, `workflow_dispatch`). Bump `version` in `pubspec.yaml`, optionally add `media/release-notes/<tag>.md`, then run the workflow with the release tag. Signing material comes from the `release` environment secrets; APKs are verified against the pinned certificate before upload.

---

<a id="contributors"></a>
## Credits

### Team
* **Nilesh Suthar** — development
* **Karan Suthar** — design

### Thanks
* **[Vinyzu](https://github.com/Vinyzu)** for the dashboard playlists row, the playlist cover collages and the German translations
* **[YouTutosJeff](https://www.youtube.com/@YouTutosJeff)** for featuring Looper in [10 Mejores APLICACIONES Android 2026](https://youtu.be/KnoETY34sgk)
* Everyone who reports bugs, suggests features and shares Looper with friends

### Online streaming
* **[Koda](https://github.com/Ivorisnoob/Koda)** by Ivorisnoob: its documented InnerTube findings and failure history shaped Looper's stream resolver and cache. Looper's Dart implementation was written from those notes, not from Koda's Kotlin.
* **[yt-dlp](https://github.com/yt-dlp/yt-dlp)**: reference for client identities and stream resolution.
* **[Inzx](https://github.com/nirmaleeswar30/Inzx)**: reference for AutoEQ and several lyrics sources.
* **[microG](https://microg.org)** and **[ReVanced GmsCore](https://github.com/ReVanced/GmsCore)**: account sign-in on Android without Google Play Services.

### Lyrics Sources
Online lyrics come from these services and projects. Lyrics belong to their artists and rights holders and are fetched for personal display only.
* **[lrc.red](https://lrc.red)**: word-synced lyrics (the default provider)
* **[LyricsPlus](https://github.com/ibratabian17/lyricsplus)**: word-synced lyrics. It's an open-source server by ibratabian17 (Apache-2.0), hosted by binimum.
* **[AMLL](https://amll.dev)**, **[NetEase](https://music.163.com)**, **[KuGou](https://www.kugou.com)**, **[Musixmatch](https://www.musixmatch.com)** and **[Lyricify](https://lyricify.app)**: word-synced lyrics, asked after the two above.
* **[BetterLyrics](https://lyrics-api.boidu.dev)**, **[Unison](https://unison.boidu.dev)**, **[SimpMusic](https://simpmusic.org)**, **[Paxsenix](https://lyrics.paxsenix.org)**, **[BiniLyrics](https://lyrics-api.binimum.org)** and YouTube captions: further synced-lyrics sources.
* **[LRCLIB](https://lrclib.net)**: line-synced lyrics from a free, open database
* **[MusicBrainz](https://musicbrainz.org)**: finds each song's ISRC so lrc.red can match it (open music database, CC0 data)
* **[am-lyrics](https://github.com/binimum/am-lyrics)** by binimum (MPL-2.0): inspired Looper's word-synced lyrics support. No code was copied; Looper's Dart implementation was written from the lyrics formats.
* **[Morphe Patches](https://github.com/MorpheApp/morphe-patches)** (GPL-3.0): reference for the NetEase, KuGou, Musixmatch and Lyricify lookups and their lyrics formats.

---

## Support

Looper Music is free and open source. If you enjoy it, you can help by starring the repo, sharing it, or supporting us on Ko-fi:

<a href="https://ko-fi.com/L2L124TL7L">
  <img src="https://ko-fi.com/img/githubbutton_sm.svg" alt="Support Looper on Ko-fi" />
</a>

---

## License

LooperMusic is free and open-source software licensed under
the GNU General Public License v3.0 (GPL-3.0).

See [LICENSE](LICENSE) for details.

If you fork, redistribute, or build another copy of Looper Music, please give credit to **[Looper Music](https://github.com/devvlooper/LooperMusic)** in your README and keep the GPL-3.0 license intact.

---

## Star History

## Star History

<a href="https://www.star-history.com/?repos=devvlooper%2FLooperMusic%2Csthrnilshaaa%2Flooper&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=devvlooper/LooperMusic%2Csthrnilshaaa/looper&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=devvlooper/LooperMusic%2Csthrnilshaaa/looper&type=date&legend=top-left" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=devvlooper/LooperMusic%2Csthrnilshaaa/looper&type=date&legend=top-left" />
 </picture>
</a>

---

<a id="contact"></a>
## Contact

Found a bug or want a feature? Open an [issue](https://github.com/devvlooper/LooperMusic/issues), or come say hi:

[![Telegram](https://img.shields.io/badge/Telegram-26A5E4?style=for-the-badge&logo=telegram&logoColor=white)](https://t.me/looperPlayer)
[![Discord](https://img.shields.io/badge/Discord-5865F2?style=for-the-badge&logo=discord&logoColor=white)](https://discord.gg/9nFHhg94wn)
