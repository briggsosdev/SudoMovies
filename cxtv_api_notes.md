# CXTv (cxtvlive.com) — reverse-engineering notes

Short version: **there is no JSON API.** Every channel page is server-rendered and the
real HLS URL sits in the player markup as `data-stream-url`. No auth, no cookies, no
signed token, no Referer check. Scraping the page HTML *is* the API.

---

## 1. Player markup

Three player variants exist on `/live-tv/<slug>` and `/live-camera/<slug>`:

| variant | markup | share (25-channel sample) |
| --- | --- | --- |
| HLS (video.js) | `<video id="my-video" ... data-stream-url="https://.../playlist.m3u8">` | ~80 % |
| YouTube | `<button class="cxp-yt" data-yt="https://www.youtube.com/embed/<ID>?autoplay=1">` | ~15 % |
| external link | `<a class="cxp-ext" href="https://...">` (site has no stream at all) | ~5 % |

The HLS URL is consumed like this on the site:

```js
videoEl = document.getElementById('my-video');
streamUrl = videoEl.getAttribute('data-stream-url');
videojs('my-video', {...}).src({ src: streamUrl, type: 'application/x-mpegURL' });
```

So extraction is one regex:

```
data-stream-url="([^"]+)"
```

### Verified examples

```
The Weather Channel
  https://twcprod-live.twc-tv.com/v1/manifest/b4d4d63a.../4.m3u8

011 News
  https://011news.akamaized.net/011news/011news/playlist.m3u8

3ABN Kids
  https://3abn.bozztv.com/3abn2/Kids_live/smil:Kids_live.smil/playlist.m3u8
```

Request with a bare `curl` (no headers) → `200` + `Content-Type: application/vnd.apple.mpegurl`.
With `Origin:` set the HLS hosts answer `Access-Control-Allow-Origin: *`, so hls.js in a
browser and Roku's Video node can both play them directly.

---

## 2. Enumerating the catalogue

### a) Sitemap — full list, cheapest

```
GET https://www.cxtvlive.com/sitemap.php
```

One XML file, contains **2 647** `/live-tv/<slug>` and **693** `/live-camera/<slug>` URLs.
No pagination, no API key. This is the best way to get the complete list; one extra
request per channel gives the stream URL.

### b) `/data/*_load.php` — the "load more" fragment API

The category / country / language listing pages ship a *second* page of cards as
server-rendered HTML fragments. Cursor is just an incrementing `next=`:

```
/data/tv_paises_list_load.php?paisurl=brazil&next=1
/data/tv_cat_list_load.php?caturl=news&next=1
/data/tv_idiomas_list_load.php?idiomaurl=english&next=1
/data/cam_paises_list_load.php?paisurl=united-states&next=1
/data/cam_cat_list_load.php?caturl=cities&next=1
```

`short=mo` is optional (mobile hint). Each response contains 24 `<li><a class="cc" href="…">`
cards plus a cursor for the next call:

```html
<span class="cxl-next" data-url="/data/tv_paises_list_load.php?paisurl=brazil&next=2"></span>
```

Stop when `.cxl-next` is absent. Brazil = 894 channels ≈ 38 pages. There is **no**
"all channels" loader (`/data/tv_list_load.php` etc. → 404); use the sitemap for a
full sweep.

### c) Other routes checked (all 404)

```
/embed/<slug>        /widget/<slug>      /api/channels
/player/<slug>       301 -> http loop
/live-tv/<slug>/embed 410
/data/*.json         /tv.json            /sitemap.xml
```

---

## 3. Per-channel metadata available on the page

| field | where |
| --- | --- |
| stable numeric id | `…/_login.php?id_canal=42` → `id_canal=(\d+)` |
| name | `<h1 id="cxp-h1">Name Live</h1>` (site appends `" Live"`) |
| short description | `<p class="sub">…</p>` inside `.cxp-hd` |
| logo | `<meta property="og:image">` (`cxtv.com.br/img/Tvs/Logo/webp-l/<hash>.webp`) |
| categories | `<div class="cxp-tags">` → `/tv/category/<slug>` links |
| language | same block → `/tv/language/<slug>` |
| country | breadcrumb JSON-LD → `/tv/country/<slug>` |
| structured data | `application/ld+json` `BroadcastService` (name, logo, url, description, areaServed, sameAs) |

Category slugs (used for grouping): `news`, `live-sports`, `watch-soccer-live`,
`movies`, `series`, `soap-operas`, `childrens`, `music-live`, `documentaries`,
`varieties`, `evangelical`, `catholic`, `weather`, `education`, `culinary`,
`culture`, `fashion`, `cars`, `public`, `telesales`, `agribusiness`, `ethnic-live`.

---

## 4. Playback gotchas

* **Geo-blocking / dead feeds.** Several US network feeds (`*.wurl.com`, `uplynk`)
  answer 200 on the playlist but refuse segments outside the US, and a few channels
  are simply offline. Validate at playback, keep the next channel as fallback.
* **Media playlists, not masters.** Most URLs return a flat `#EXTINF` segment list
  (6 s segments) rather than a master with variants. Roku handles both, but there is
  no manual quality selection on those.
* **`smil:` Wowza URLs** (`…/smil:ttv.stream.smil/playlist.m3u8`) are unreliable on
  Roku — treat as low priority.
* **Odd ports / plain HTTP** (`:1935`, `:3764`, `:3972`, `http://…`). Roku usually
  plays them, but some firmware/network combos refuse; keep HTTPS-443 feeds first.
* **YouTube-backed channels cannot be played** by the Roku `Video` node (no public
  embed API) — they are skipped by the generator.
* URLs are **static** (no expiring token), so a cached list keeps working until the
  channel owner rotates the feed; re-run the generator every few weeks.

---

## 5. Generator in this repo

`gen_cxtv.py` — sitemap sweep → `components/CxtvChannels.brs` (+ `cxtv.m3u` with `--m3u`):

```
python gen_cxtv.py                 # all 2 647 channels
python gen_cxtv.py --limit 20      # quick sample
python gen_cxtv.py --cams --m3u    # add the 693 live cams + write a playlist
```

Output objects match the shape used by `PlutoChannels.brs` / `FreecastChannels.brs`
(`id, title, thumbnail, url, epgId, genre, genreId, chNo, description, source`).

### Full run result (10 Nov 2026)

```
pages probed (sitemap)    : 2647   (8 workers, ~4 min, DNS-cached)
unique HLS channels       : 1903   (after dedup; 382 youtube, 306 no-stream, 54 dup URL)
liveness pass             : 1373   (playlist + first segment, 3 retries)
strict codec pass         : 1212   (H.264 + AAC, verified per stream)
genre split (final)       : tvshows 743 | news 192 | movies 108 | sports 76 | docs 62 | kids 31
output                    : components/CxtvChannels.brs (1212 records, ~740 KB), cxtv.m3u
rejected (strict pass)    : 344 -> 183 of them were false rejects (see below)
```

The two-step drop (1903 -> 1373 -> 1212) is deliberate: `--validate` removes stale
feeds, then `verify_cxtv.py` removes anything that is not H.264 + AAC.

Note on the 183: they were all H.264 + AAC + a SCTE-35 splice-info PID
(stream_type 0x86). The first verifier labelled 0x86 as DTS and dropped them.
`recheck_dts.py` re-probed them with the corrected table and recovered every one.

---

## 6. Will it actually play on Roku?

Answer: **yes, for the 1,212 channels that survived `verify_cxtv.py` we have direct
evidence (playlist -> variant -> first segment -> PMT/fMP4 codec read) that they are
H.264 + AAC HLS** — the single combination every Roku decodes. The rest were dropped
rather than shipped.

Measured (10 Nov 2026, US connection):

| check | sample | result |
| --- | --- | --- |
| playlist reachable + valid `#EXTM3U` | 80 | 81 % (50 master, 14 TS media, 1 fMP4, 15 unreachable) |
| playlist **and** first segment | 30 (3 retries) | 73 % playable, 27 % dead (403/404/502/non-m3u8) |
| strict H.264 + AAC | 1373 | 1212 pass, 161 reject (183 were false rejects, recovered) |

What does **not** play, and is excluded:

* 382 YouTube-backed channels (Roku has no embed player for them)
* stale / geo-locked / rotated feeds — CXTv never prunes these from the sitemap
* `smil:` Wowza URLs, plain-HTTP hosts that older firmware dislikes
* TLS-broken hosts (`TLSV1_UNRECOGNIZED_NAME`, e.g. `nos.tv.br`)
* HEVC, AC-3/E-AC-3, MP2/MP3 audio, AV1, encrypted uplynk segments

App-side changes (no playback plumbing needed):

* `LiveTvPlayUrl()` already sets `content.streamFormat = "hls"` unconditionally
  (`LiveTvScene.brs:1890`), so these URLs use the existing free-lineup path.
* `LiveTvAppendCxtvChannels()` appends the bundled list after the Samsung
  lineup at hand-off, and both caps are removed (`LiveTvMaxChannels()` and
  `LiveTvCxtvMaxChannels()` now return 0 = unlimited), so the whole list is
  reachable instead of being truncated at 90.
* `CxtvChannels.brs` is now wired into both `LiveTvTask.xml` and
  `LiveTvScene.xml` (the earlier Pluto/Freecast lists were orphaned for exactly
  this reason).
* These channels carry no EPG (`epgId: ""`), so the guide panel stays empty for
  them; they show title-only rows.
* `LiveTvCacheSchema` bumped to 3 so installed clients refetch instead of serving
  the old 90-channel cache.

Refresh (feeds rot; re-run whenever the list feels stale):

```
python gen_cxtv.py --validate --m3u     # scrape + liveness (writes BRS)
python verify_cxtv.py --workers 16 --report rejects.txt --m3u cxtv.m3u   # strict H.264+AAC
```
