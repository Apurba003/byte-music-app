# Byte Roadmap

Byte by **Apurba Laskar (@Apurba003)**. This is a fresh rebuild of the
original Byte app (the old source was lost; only the APK remained).
Everything listed as "included" works; everything below is honestly
planned, not fake buttons.

## Included now (v1.0)

- Search + full-song playback (JioSaavn web API)
- Reliable playback: auto-retry with fresh stream URL at lower quality,
  resuming from the same position; skip with a message if a song fails
- Background play + notification controls, queue, seek, shuffle, repeat
- AudioLab: equalizer presets, bass/treble, playback speed, sleep timer
- Lyrics (LRCLIB)
- Liked songs, playlists (create/add/remove), recently played
- Playlist share/import by code
- Downloads for offline play, local music files from the phone
- Stats: most-played songs with play counts
- Theme accent colours, dark UI in the old Byte style (black background,
  pink/red brand, floating glass mini-player, shelves)
- Home shelves: Trending now, Charts, New releases, Top playlists
  (JioSaavn browse modules, curated-search fallback)
- Search tabs: Songs / Albums / Artists / Playlists; album & playlist
  pages (play all, shuffle); artist pages (top songs, top albums)
- Queue page (jump, remove, clear) + play next / add to queue
- Song menu everywhere: play next, queue, like, playlist, download,
  share, lyrics
- Playlist import from a pasted text list (Title - Artist per line)
- Backup / restore of the whole library as JSON via clipboard
- Crossfade 0-12s (fade-out/fade-in on track change), sleep timer
  end-of-song option, streaming quality selector (Auto/320/160/96)

## Planned phases

### Phase 2 - Accounts and import
- Spotify / YouTube Music / JioSaavn / Gaana / Apple Music / Amazon Music /
  SoundCloud / Deezer playlist import (needs each service's login flow;
  the old app had these, they must be rebuilt one by one and tested)
- Cloud sync

### Phase 3 - Social and casting
- Listen together / party mode
- Cast to TV/speakers (Chromecast/DLNA)
- Scrobbling (ListenBrainz/Last.fm)

### Phase 4 - Smart features
- DJ mode (voice requests, auto-mix transitions)
- Recommendations ("For You")
- SMB / WebDAV network music sources
- Lock-screen artwork styles and icon packs from the old app
- True two-deck crossfade / automix transitions

## Notes

- Playback quality: 320 kbps first, automatically falls back to
  160/96 kbps on weak networks instead of stopping.
- The APK is built by GitHub Actions on every push to `main` and
  published on the Releases page for anyone to download.
