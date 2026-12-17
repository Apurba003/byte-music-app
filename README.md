# Byte 🎵

A simple, reliable music player for Android, built with Flutter.

**Created and owned by [Apurba Laskar](https://github.com/Apurba003) (@Apurba003).**

## Download the APK

Every push to `main` builds the app automatically with GitHub Actions:

- **Releases** (easiest): open the repo's **Releases** page and download
  `app-release.apk` from the latest release.
- **Actions artifact**: open the **Actions** tab → latest *Build Byte APK*
  run → download the `byte-apk` artifact.

Install the APK on your phone (allow "install from unknown sources" if asked).

## Features

- Search and play full songs (JioSaavn web API)
- Background playback with notification controls (play/pause/next/previous)
- Queue, seek bar, shuffle and repeat (off / all / one)
- **Reliable playback**: if a stream stalls or expires, Byte automatically
  retries with a fresh stream URL at a lower quality and **resumes from the
  same position** — the song never restarts from the beginning. If a song
  truly cannot play, it skips to the next one with a message.
- Liked songs and recently played, stored on the device
- **AudioLab**: equalizer presets (Flat, Bass Boost, Vocal, Treble, Rock,
  Pop, Jazz, Classical), bass/treble sliders, playback speed control
  (0.5x–2x) and a sleep timer. Effects are applied through the Android
  audio pipeline; on phones without audio effects they simply do nothing
  instead of crashing.

## Build it yourself

```bash
flutter pub get
flutter build apk --release --target-platform android-arm64
```

The APK is created at `build/app/outputs/flutter-apk/app-release.apk`.
The Gradle wrapper jar is not committed; GitHub Actions fetches it from a
fresh Flutter scaffold during the build (see `.github/workflows/build.yml`).
For a local build, run `flutter create --platforms=android .` once in a
copy of this folder, or copy `gradlew` + `gradle/wrapper/gradle-wrapper.jar`
from any Flutter project.

## Tech

- Flutter + Dart
- `just_audio` for playback, `audio_service` for background audio
- `shared_preferences` for liked/recent songs
- Stream URLs are DES-decrypted in-app (`lib/song.dart`)

## Credits

Byte is created and owned by **Apurba Laskar** ([@Apurba003](https://github.com/Apurba003)).
