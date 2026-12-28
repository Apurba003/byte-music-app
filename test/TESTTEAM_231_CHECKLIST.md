# TEST TEAM 231 — Saiyaara Slowed+Reverb Couldn't play (22 Dec shaam)

Live check (22 Dec ~17:10 IST, VM se):
- JioSaavn catalogue `jiosaavn-api-privatecvc2.vercel.app/search/songs` = **402 DEPLOYMENT_DISABLED**, CORS nahi. Pehli service band hai.
- byte-proxy ping = 200, CORS ok. Play test-id = 206 audio/mp4 range ok.
- Saiyaara Slowed ids (EToYvJNsvAI, UV9ukE3bsF0, 7dkvKkVHOyk) proxy play = **502 "Sign in to confirm you're not a bot"**, range/no-range/low sab.
- Alternative catalogue `jiosaavn-api-beta.vercel.app` + `jiosaavn-api-2.vercel.app` = 200 CORS *, Saiyaara milta hai, lekin unke aac.saavncdn.com link = **404** (range/plain/referer sab). Sirf API badalna kaafi nahi, CDN link verify karna hoga.

Automated: `test/testteam_231_test.dart` 3/4 pass, 1 FAIL:
- FAIL: pehli service dead link de toh proxy kabhi try hi nahi hota (fallbackCalls=4, proxyCalls=0), wahi dead link retry hota rehta hai. `_sourceFor` direct link milte hi return kar deta hai; load fail par recovery phir catalogue hi poochti hai.
- Pass: catalogue null (402) -> proxy baje; proxy fail -> catalogue good baje; sab fail -> notice.

Dev fix verify shart: testteam_231 4/4 + live Saiyaara slowed iPhone web par baje (device-only). Delivery is FAIL ke saath mat karna.
