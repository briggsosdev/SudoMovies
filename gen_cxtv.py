#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
gen_cxtv.py - build a channel list from cxtvlive.com (CXTv).

How it works (reverse-engineering notes)
----------------------------------------
CXTv does not expose a JSON API. Every channel page is server rendered and
carries the real HLS URL in the player markup:

    <video id="my-video" ... data-stream-url="https://.../playlist.m3u8">

Other player variants on the same site:
    <button class="cxp-yt" data-yt="https://www.youtube.com/embed/ID...">   (YouTube)
    <a class="cxp-ext" href="https://...">                                  (external link)

So the "API" is:
    1. https://www.cxtvlive.com/sitemap.php          -> all channel URLs
    2. GET <channel url>                             -> data-stream-url (m3u8)

No auth, no cookies, no signed token, no Referer needed. The HLS hosts answer
with `Access-Control-Allow-Origin: *`, so hls.js / Roku / VLC can play them
straight away.

Outputs
-------
    components/CxtvChannels.brs   (function CxtvChannelList() as Object)
    cxtv.m3u                      (only with --m3u)

Usage
-----
    python gen_cxtv.py                 # all channels
    python gen_cxtv.py --limit 20      # quick sample
    python gen_cxtv.py --cams          # include /live-camera/ pages too
    python gen_cxtv.py --m3u           # also write an .m3u playlist
"""

import argparse
import concurrent.futures
import html
import os
import re
import socket
import sys
import threading
import time
import urllib.request

# --- DNS cache -----------------------------------------------------------
# Every urlopen() performs a fresh getaddrinfo(). After a couple of thousand
# page fetches the Windows resolver can block inside getaddrinfo, which
# IGNORES socket timeouts - so no read deadline can rescue that worker, and
# two runs in a row stalled at exactly 2600/2647 with 47 threads parked
# there. The scrape only talks to one host, so cache lookups per process.
_GAI = socket.getaddrinfo
_GAI_CACHE = {}
_GAI_LOCK = threading.Lock()


def _cached_getaddrinfo(host, port, *args, **kwargs):
    key = (host, port, args, tuple(sorted(kwargs.items())))
    hit = _GAI_CACHE.get(key)
    if hit is not None:
        return hit
    with _GAI_LOCK:
        hit = _GAI_CACHE.get(key)
        if hit is None:
            hit = _GAI(host, port, *args, **kwargs)
            _GAI_CACHE[key] = hit
    return hit


socket.getaddrinfo = _cached_getaddrinfo

ABANDONED = False

BASE = "https://www.cxtvlive.com"
UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"

# CXTv category -> genre used by this Roku app
GENRE_MAP = {
    "news": "news",
    "live-sports": "sports",
    "watch-soccer-live": "sports",
    "movies": "movies",
    "series": "tvshows",
    "soap-operas": "tvshows",
    "varieties": "tvshows",
    "culture": "tvshows",
    "culinary": "tvshows",
    "fashion": "tvshows",
    "cars": "tvshows",
    "music-live": "tvshows",
    "evangelical": "tvshows",
    "catholic": "tvshows",
    "telesales": "tvshows",
    "childrens": "kids",
    "documentaries": "docs",
    "education": "docs",
    "weather": "docs",
    "public": "docs",
    "agribusiness": "docs",
    "ethnic-live": "docs",
}
SKIP_CATEGORIES = {"high-definition-hd"}


def read_body(r, limit=None, budget=20):
    """Read a response with a HARD wall-clock deadline.

    urlopen(timeout=) only bounds each socket wait, so a server that trickles
    bytes (or blackholes the body after the headers) can pin a worker for
    hours - this actually hung two full scrapes at 2600/2647. Reading with
    read1() plus a per-recv socket timeout capped at the remaining budget
    makes the whole body read fail fast no matter how the peer behaves.
    """
    deadline = time.time() + budget
    chunks, total = [], 0
    sock = None
    try:
        sock = r.fp.raw._sock  # HTTPResponse -> BufferedReader -> SocketIO
    except Exception:  # noqa: BLE001
        sock = None
    read1 = getattr(r, "read1", r.read)
    while True:
        remaining = deadline - time.time()
        if remaining <= 0:
            break
        if limit is not None and total >= limit:
            break
        n = 65536 if limit is None else min(65536, limit - total)
        if sock is not None:
            try:
                sock.settimeout(remaining)
            except Exception:  # noqa: BLE001
                pass
        chunk = read1(n)
        if not chunk:
            break
        chunks.append(chunk)
        total += len(chunk)
    return b"".join(chunks)


def get(url, timeout=20):
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return read_body(r, limit=4_000_000, budget=timeout).decode("utf-8", "replace")


def run_bounded(fn, items, workers, stall=90, label="phase", on_result=None):
    """Map fn over items in threads, but NEVER wait forever.

    If no task finishes for `stall` seconds the rest are abandoned and the
    caller carries on with the results collected so far. This is the last
    line of defence for syscalls that ignore socket timeouts (getaddrinfo).
    """
    global ABANDONED
    pool = concurrent.futures.ThreadPoolExecutor(max_workers=workers)
    futures = {pool.submit(fn, item): i for i, item in enumerate(items)}
    out = [None] * len(items)
    pending = set(futures)
    done_n = 0
    last = time.time()
    try:
        while pending:
            done, pending = concurrent.futures.wait(
                pending, timeout=10, return_when=concurrent.futures.FIRST_COMPLETED
            )
            if not done:
                if time.time() - last > stall:
                    ABANDONED = True
                    print("  %s watchdog: abandoning %d stuck tasks after %ds"
                          % (label, len(pending), stall))
                    sys.stdout.flush()
                    break
                continue
            last = time.time()
            for fut in done:
                idx = futures[fut]
                try:
                    out[idx] = fut.result()
                except Exception as e:  # noqa: BLE001
                    out[idx] = None
                done_n += 1
                if on_result is not None:
                    on_result(idx, out[idx], done_n)
    finally:
        for fut in pending:
            fut.cancel()
        pool.shutdown(wait=False)
    return out, done_n


def first(pattern, text, flags=0, default=""):
    m = re.search(pattern, text, flags)
    return m.group(1) if m else default


def probe_stream(url, timeout=15):
    """Cheap liveness check: playlist must be #EXTM3U, then the first media
    segment must answer 200/206. Follows a master to its first variant.

    This is what separates "CXTv lists it" from "Roku can actually open it" --
    ~20% of the catalogue is stale, geo-locked or has a rotated path.
    """
    def raw(u, rng=False):
        hdr = {"User-Agent": UA, "Origin": BASE}
        if rng:
            hdr["Range"] = "bytes=0-1"
        return urllib.request.urlopen(urllib.request.Request(u, headers=hdr), timeout=timeout)

    try:
        with raw(url) as r:
            body = read_body(r, limit=300_000, budget=timeout).decode("utf-8", "replace")
    except Exception as e:  # noqa: BLE001
        return "playlist: %s" % type(e).__name__

    if "#EXTM3U" not in body:
        return "playlist: not m3u8"

    line = next((l.strip() for l in body.splitlines() if l.strip().startswith("#EXT-X-STREAM-INF")), None)
    if line:
        lines = [l.strip() for l in body.splitlines() if l.strip()]
        i = lines.index(line)
        nxt = next((x for x in lines[i + 1:] if not x.startswith("#")), None)
        if not nxt:
            return "master: no variant"
        url = nxt if nxt.startswith("http") else url.rsplit("/", 1)[0] + "/" + nxt
        try:
            with raw(url) as r:
                body = read_body(r, limit=300_000, budget=timeout).decode("utf-8", "replace")
        except Exception as e:  # noqa: BLE001
            return "variant: %s" % type(e).__name__

    seg = next((l.strip() for l in body.splitlines() if l.strip() and not l.startswith("#")), None)
    if not seg:
        return "playlist: no segment"
    seg = seg if seg.startswith("http") else url.rsplit("/", 1)[0] + "/" + seg
    try:
        with raw(seg, rng=True) as r:
            r.read(2)
            if r.status not in (200, 206):
                return "segment: http %d" % r.status
    except Exception as e:  # noqa: BLE001
        return "segment: %s" % type(e).__name__
    return ""



def parse_channel(url):
    try:
        page = get(url)
    except Exception as e:  # noqa: BLE001 - scrape best effort
        return {"error": "%s: %s" % (url, e)}

    stream = html.unescape(first(r'data-stream-url="([^"]+)"', page))
    yt = first(r'data-yt="([^"]+)"', page)
    if not stream:
        return {"skip": "youtube" if yt else "no-stream", "url": url}

    title = first(r'(?s)<div class="cxp-hd">.*?<h1[^>]*>(.*?)</h1>', page)
    if not title:
        title = first(r'<meta property="og:title" content="([^"]*?)(?: Live:| \| CXTv)', page)
    title = html.unescape(re.sub(r"\s+", " ", title)).strip()
    # the site appends " Live" to the <h1> of every channel
    if title.lower().endswith(" live"):
        title = title[:-5].strip()

    logo = html.unescape(first(r'<meta property="og:image" content="([^"]+)"', page))
    sub = first(r'(?s)<div class="cxp-hd">.*?<p class="sub">(.*?)</p>', page)
    desc = sub or first(r'"description":"(.*?)","areaServed"', page) or first(
        r'<meta name="description" content="([^"]*)"', page
    )
    desc = html.unescape(desc).replace('\\"', '"').replace('\\/', '/').strip()

    # the channel's own category tags (header menu links come first, so scope it)
    tags = first(r'(?s)<div class="cxp-tags">(.*?)</div>', page)
    cats = re.findall(r'/tv/category/([a-z0-9\-]+)', tags)
    cat = next((c for c in cats if c not in SKIP_CATEGORIES), "")
    langs = re.findall(r'/tv/language/([a-z0-9\-]+)', tags)
    language = langs[0] if langs else ""
    country = first(r'"position":3,"name":"[^"]*","item":"[^"]*/tv/country/([a-z0-9\-]+)"', page)
    cid = first(r"id_canal=(\d+)", page) or re.sub(r".*/", "", url)

    return {
        "id": cid,
        "slug": re.sub(r".*/", "", url),
        "title": title or re.sub(r".*/", "", url),
        "logo": logo,
        "url": stream,
        "desc": desc,
        "genre": GENRE_MAP.get(cat, "tvshows"),
        "category": cat,
        "language": language,
        "country": country,
    }


def esc(s):
    return str(s).replace('"', '""').replace("\r", " ").replace("\n", " ")


def write_brs(channels, path):
    out = ["' Auto-generated CXTv channel list.", "function CxtvChannelList() as Object", "    result = []"]
    for c in channels:
        out += [
            "    ch = {",
            '        id: "%s",' % esc(c["id"]),
            '        title: "%s",' % esc(c["title"]),
            '        thumbnail: "%s",' % esc(c["logo"]),
            '        url: "%s",' % esc(c["url"]),
            '        epgId: "",',
            '        genre: "%s",' % esc(c["genre"]),
            '        genreId: "%s",' % esc(c["genre"]),
            '        language: "%s",' % esc(c["language"]),
            '        country: "%s",' % esc(c["country"]),
            "        chNo: 0,",
            '        description: "%s",' % esc(c["desc"]),
            '        source: "cxtv"',
            "    }",
            "    result.Push(ch)",
        ]
    out += ["    return result", "end function", ""]
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(out))


def write_m3u(channels, path):
    lines = ["#EXTM3U"]
    for c in channels:
        lines.append(
            '#EXTINF:-1 tvg-id="%s" tvg-logo="%s" tvg-language="%s" tvg-country="%s" group-title="%s",%s'
            % (esc(c["id"]), esc(c["logo"]), esc(c["language"]), esc(c["country"]), esc(c["category"] or c["genre"]), c["title"])
        )
        lines.append(c["url"])
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines) + "\n")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--limit", type=int, default=0, help="only probe N pages")
    ap.add_argument("--cams", action="store_true", help="include /live-camera/ pages")
    ap.add_argument("--m3u", action="store_true", help="also write cxtv.m3u")
    ap.add_argument("--validate", action="store_true", help="drop feeds whose playlist/segment fails")
    ap.add_argument("--workers", type=int, default=8)
    args = ap.parse_args()

    print("fetching sitemap ...")
    sitemap = get(BASE + "/sitemap.php")
    urls = re.findall(r"<loc>(%s/live-tv/[^<]+)</loc>" % re.escape(BASE), sitemap)
    if args.cams:
        urls += re.findall(r"<loc>(%s/live-camera/[^<]+)</loc>" % re.escape(BASE), sitemap)
    urls = list(dict.fromkeys(urls))
    if args.limit:
        urls = urls[: args.limit]
    print("pages to probe: %d" % len(urls))

    results, seen = [], set()
    skipped = {}

    def on_page(idx, r, n):
        if r is None or "title" not in r:
            why = (r or {}).get("skip") or (r or {}).get("error") or "unknown"
            skipped[why] = skipped.get(why, 0) + 1
        elif r.get("url") in seen:
            skipped["duplicate"] = skipped.get("duplicate", 0) + 1
        else:
            seen.add(r["url"])
            results.append(r)
        if n % 100 == 0:
            print("  %d/%d  kept=%d" % (n, len(urls), len(results)))
            sys.stdout.flush()

    pages, done = run_bounded(parse_channel, urls, args.workers, stall=90, label="scrape", on_result=on_page)
    print("  scraped %d/%d pages" % (done, len(urls)))
    sys.stdout.flush()

    results.sort(key=lambda c: (c["genre"], c["title"].lower()))

    if args.validate:
        print("validating %d streams (playlist + first segment) ..." % len(results))
        sys.stdout.flush()
        verdicts, checked = run_bounded(
            probe_stream, [c["url"] for c in results], args.workers, stall=120, label="validate"
        )
        print("  checked %d/%d streams" % (checked, len(results)))
        alive, reasons = [], {}
        for c, why in zip(results, verdicts):
            if why is None:
                why = "not checked (watchdog)"
            if why:
                reasons[why] = reasons.get(why, 0) + 1
            else:
                alive.append(c)
        print("  alive=%d  dropped=%d" % (len(alive), len(results) - len(alive)))
        for k, v in sorted(reasons.items(), key=lambda kv: -kv[1])[:8]:
            print("    %3d  %s" % (v, k))
        results = alive

    write_brs(results, "components/CxtvChannels.brs")
    print("wrote components/CxtvChannels.brs (%d channels)" % len(results))
    if args.m3u:
        write_m3u(results, "cxtv.m3u")
        print("wrote cxtv.m3u")

    print("skipped:", ", ".join("%s=%d" % kv for kv in sorted(skipped.items())) or "none")
    by_genre = {}
    for c in results:
        by_genre[c["genre"]] = by_genre.get(c["genre"], 0) + 1
    print("by genre:", by_genre)

    if ABANDONED:
        # Abandoned worker threads can be parked in a syscall that ignores
        # timeouts; the interpreter would join them at exit and hang. All
        # files are written by now, so leave without waiting.
        sys.stdout.flush()
        sys.stderr.flush()
        os._exit(0)


if __name__ == "__main__":
    main()
