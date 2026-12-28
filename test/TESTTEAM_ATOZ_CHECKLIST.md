# Byte A-to-Z TEST checklist (test team, 22 Dec 2026, v2.0.29+229)
Rule: fix nahi, sirf pass/fail. Automated = flutter test (test/ ke 100 test files).
Device-only = asli iPhone/Android/Windows par hi proof hoga.

## Feature -> automated coverage
- [ ] Search + suggestion tap fill/search, arrow fill-only (search_suggestion_test, parse_test, audit_web_features)
- [ ] Play/pause, seek, speed, lock media (player_test, v13_playback, v143_lock_media, v13_lock_screen)
- [ ] Next/prev, queue, up-next, shuffle (queue_test, v141_up_next, v145_up_next)
- [ ] Autoplay/auto-advance, no repeat-same, no skip-all, old-audio-na-baje (audit_221/222/224/225/226)
- [ ] Repeat one/all, song gap (v145_song_gap, audit_222)
- [ ] Liked, like button (v144_like_button, library_test, cloud_sync)
- [ ] Download All liked, background, retry, hang watchdog, rate cap (audit_228, testteam_228)
- [ ] Playlist create/edit/import, library, history, stats (library_test, import_test, v142_imports, link_import)
- [ ] Lyrics sync, dual lyrics, translate (lrc_test, lyrics_service, v141_lyrics_sync, v143_dual_lyrics, v14_lyrics_full)
- [ ] Highest quality: iOS MP4 high, 50kbps last, load hang recovery (audit_229, testteam_229, testteam_228)
- [ ] Byte Connect: controller silent, transfer, offline takeover (audit_227, cloud_sync)
- [ ] Account sync: likes/playlists/settings, delete travel, conflict, offline queue, sign-out (cloud_sync, v13_sync_ui, v142_login_flow)
- [ ] Settings: quality Best default, theme, keep-screen-on (testteam_228, v142_keep_screen_on, screens_test)
- [ ] Crossfade/automix/DJ/party/listen-together (crossfade, automix_*, dj_*, v143_party*, v145_party*)
- [ ] AudioLab, equalizer, volume/loudness parity (v14_audio_lab, v145_audio_lab_every_song, v1451_pc_sound)
- [ ] Screens/UI same-to-same, home/library/search/settings render (screens_test, dj_screens, v141_player_design, v144_spotify_home)
- [ ] Web: no zoom, lite, 5s refresh, lock icon stable (audit_226, v14_spotify_web, audit_web_features)
- [ ] Backup/import/export, local music, sources/cast (import_test, v13_sources_cast, v141_music_apps_ui)

## Device-only (VM mein proof nahi)
- iPhone web lock/background autoplay, lock back/next/play-pause asal device par
- Android tablet wired headphone + lyrics + Download All chalte hue stutter
- Asli do-device Byte Connect (A baje, B silent control, transfer)
- 50+ liked asal background download (Android/iPhone tab-hidden/Windows minimize)
- Player bitrate label highest asal network par, Windows installer install/run
- Asli account login + sync do asal device par

## Run
TMPDIR alag rakhna (shared /tmp 512MB bhar jata hai, dusri teams ke flutter se takkar).
flutter test -j 2 --reporter expanded

## Result 22 Dec 2026 (v2.0.29+229, dusri teams ke saath parallel chala)
- Full suite: 949 pass, 8 fail (bughunt 4 + player 4, sab timeout/No element, load ke neeche)
- Wahi 2 file akele dobara: 12/12 PASS (34s) — fail flaky/load wala, asal bug reproduce nahi hua
- Dhyaan: run ke beech audit_230_test.dart naya aaya (build team edit kar rahi thi), tree stable nahi tha
- Pehla run shared /tmp full (512MB) se loading fail — TMPDIR alag rakh ke theek hua
- Verdict: automated A-to-Z PASS (flaky note ke saath), device-only list upar baki
