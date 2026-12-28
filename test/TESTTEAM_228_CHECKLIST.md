# Byte 2.0.28 TEST checklist (test team)
## Liked Download All
- [x] 10/10, 25 mixed hang/fail/slow: baki sab done, queue na ruke
- [x] fail retry 3, flaky teesri baar done; hang watchdog abandon, zombie late-finish ignore
- [x] double-tap duplicate nahi; chalte queue mein add bhi download
- [x] web sequential 1-1, hidden/resume complete; background freeze resume (akela pass, parallel run mein flaky)
- [x] restart persisted queue restore; already-downloaded skip
- [ ] DEVICE: asli liked list (50+) Android background + iPhone web tab hidden + Windows minimize
## Stutter/lag
- [x] playback streaming par download 1-1, band par 2 parallel
- [FAIL] fetchToFile rate cap: 192KB@64KB/s expected >=1800ms, actual ~1019ms (throttle aadha asar)
- [ ] DEVICE: wired headphone, lyrics screen, Download All chalte hue gaana; 151kbps OPUS wala case
## Highest quality
- [x] 320 AAC > 160 Opus; Opus160 > AAC128; iOS highest MP4; DRC excluded
- [x] settings wifi/mobile/download default Best
- [ ] DEVICE: player mein bitrate label sabse high dikhe, download file size/bitrate
