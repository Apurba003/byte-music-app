# Byte 2.0.29 TEST checklist (test team)
Bug: iPhone web gaana load nahi, MP4A 50kbps itag139, 0:00 atka (Apu video 22 Dec)
Tests: test/testteam_229_test.dart (5)
- [x] iOS preferMp4 high: 141/256 jeete, opus ignore, 139 nahi
- [x] sirf 139+140: 140 chune, 50kbps last resort
- [x] resolver: pehla client sirf 139, dusre ka 140 aaye
- [x] web pehla source load fail: dusra baje, retry quality high hi (step-down se 139 par na gire)
- [ ] web pehla source load HANG: timeout ke baad dusra baje — ABHI FAIL (8s mein recovery nahi, loadTimeout 400ms set karke bhi). Yahi 0:00 atka wala reproduce hai. Build team fix kare: hang element ko chhod/dispose karke fresh element/source try ho.
Device-only: asli iPhone web par wahi gaana load+baje, bitrate label 50kbps na ho jab higher MP4 mile.
Verify command: flutter test test/testteam_229_test.dart (5/5 chahiye delivery se pehle)
