#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
verify_cxtv.py - keep only CXTv channels we KNOW play on Roku.

A URL returning HTTP 200 is not enough: the segment has to be a container the
Video node understands, with H.264 video and AAC audio, otherwise the channel
shows a black screen or plays silent on some devices.

For every channel this script:
  1. fetches the playlist (follows a master to its first variant)
  2. fetches the init/first media segment (ranged, 400 KB cap)
  3. reads the codecs: PMT stream types for MPEG-TS, stsd fourccs for fMP4
  4. drops anything that is not H.264 + AAC in TS or fMP4
  5. rewrites components/CxtvChannels.brs with only the survivors

Usage
-----
    python verify_cxtv.py                     # verify + rewrite in place
    python verify_cxtv.py --limit 20          # sample
    python verify_cxtv.py --report rejects.txt
"""

import argparse
import concurrent.futures
import os
import re
import socket
import sys
import threading
import time
import urllib.error
import urllib.request

# Same DNS cache as gen_cxtv.py: getaddrinfo ignores socket timeouts, and a
# 1400-channel verification makes thousands of lookups.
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

UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/124.0 Safari/537.36"
BRSPATH = "components/CxtvChannels.brs"

VIDEO = {0x01: "MPEG-2", 0x02: "MPEG-2", 0x10: "MPEG-4", 0x1B: "H.264", 0x24: "HEVC", 0x2A: "AVS", 0x33: "VVC"}
AUDIO = {0x03: "MP2", 0x04: "MP3", 0x0F: "AAC", 0x11: "AAC", 0x1C: "AAC", 0x81: "AC-3", 0x87: "E-AC-3"}
# 0x86 is NOT audio: in HLS transport streams that stream_type is the SCTE-35
# splice-info PID (ad markers). Labelling it DTS rejected 183 perfectly good
# H.264+AAC channels (AccuWeather, Fox Weather, Tubi ...). 0x86 is DTS only in
# Blu-ray M2TS, which is not what CXTv serves.
METADATA = {0x06: "private", 0x15: "metadata", 0x82: "SCTE/ATSC", 0x86: "SCTE-35", 0x0B: "DSM-CC"}
FOURCC = {
    b"avc1": "H.264", b"avc3": "H.264", b"hvc1": "HEVC", b"hev1": "HEVC",
    b"av01": "AV1", b"mp4a": "AAC", b"ac-3": "AC-3", b"ec-3": "E-AC-3",
    b"Opus": "Opus", b"mp3 ": "MP3",
}


class Reject(Exception):
    pass


def fetch(url, limit=None, timeout=15, rng=False):
    hdr = {"User-Agent": UA, "Origin": "https://www.cxtvlive.com"}
    if rng:
        hdr["Range"] = "bytes=0-0"
    with urllib.request.urlopen(urllib.request.Request(url, headers=hdr), timeout=timeout) as r:
        if r.status not in (200, 206):
            raise Reject("http %d" % r.status)
        return read_body(r, limit=limit, budget=timeout)


def read_body(r, limit=None, budget=15):
    """Wall-clock bounded body read: read1() + a per-recv socket timeout that
    shrinks to the time left. A trickling/blackholed peer otherwise defeats
    urlopen(timeout=), which only bounds each individual socket wait."""
    deadline = time.time() + budget
    chunks, total = [], 0
    sock = None
    try:
        sock = r.fp.raw._sock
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


def abspath(base, u):
    return u if u.startswith("http") else base.rsplit("/", 1)[0] + "/" + u


def parse_pmt(ts):
    """PAT -> PMT, returns the set of codec names declared for the program."""
    pmt_pid = None
    for off in range(0, len(ts) - 188, 188):
        if ts[off] != 0x47:
            continue
        pid = ((ts[off + 1] & 0x1F) << 8) | ts[off + 2]
        if not (ts[off + 1] & 0x40):
            continue
        afc = (ts[off + 3] >> 4) & 0x3
        if not afc & 0x1:
            continue
        p = off + 4 + ((ts[off + 4] + 1) if afc & 0x2 else 0)
        if pid == 0 and pmt_pid is None:
            sec = ts[p + 1 + ts[p]:][:1024]
            seclen = ((sec[1] & 0x0F) << 8) | sec[2]
            body = sec[8:3 + seclen - 4]
            for i in range(0, len(body) - 3, 4):
                if ((body[i] << 8) | body[i + 1]) != 0:
                    pmt_pid = ((body[i + 2] & 0x1F) << 8) | body[i + 3]
                    break
        elif pid == pmt_pid:
            sec = ts[p + 1 + ts[p]:][:1024]
            seclen = ((sec[1] & 0x0F) << 8) | sec[2]
            i, end = 12 + (((sec[10] & 0x0F) << 8) | sec[11]), 3 + seclen - 4
            kinds = set()
            while i + 5 <= end:
                st = sec[i]
                kinds.add(VIDEO.get(st) or AUDIO.get(st) or METADATA.get(st) or "?0x%02X" % st)
                i += 5 + (((sec[i + 3] & 0x0F) << 8) | sec[i + 4])
            if kinds:
                return kinds
    return set()


def check(ch, attempts=2):
    """Return None when the channel is known-good, else a short reject reason."""
    last = "unknown"
    for _ in range(attempts):
        try:
            return _check_once(ch)
        except Reject as e:
            last = str(e)
        except urllib.error.HTTPError as e:
            # 4xx is definitive: the path is gone, do not waste a retry
            last = "http %d" % e.code
            if 400 <= e.code < 500:
                break
        except Exception as e:  # noqa: BLE001 - network noise, retry
            last = type(e).__name__
    return last


def _check_once(ch):
    url = ch["url"]
    if "smil:" in url:
        raise Reject("wowza smil")
    body = fetch(url, limit=300_000).decode("utf-8", "replace")
    if "#EXTM3U" not in body:
        raise Reject("not m3u8")

    lines = [l.strip() for l in body.splitlines() if l.strip()]
    for i, l in enumerate(lines):
        if l.startswith("#EXT-X-STREAM-INF"):
            nxt = next((x for x in lines[i + 1:] if not x.startswith("#")), None)
            if not nxt:
                raise Reject("master without variants")
            url = abspath(url, nxt)
            body = fetch(url, limit=300_000).decode("utf-8", "replace")
            lines = [l.strip() for l in body.splitlines() if l.strip()]
            break

    seg = next((l for l in lines if not l.startswith("#")), None)
    if not seg:
        raise Reject("playlist without segments")
    init = next((l.split('URI="')[1].split('"')[0] for l in lines if l.startswith("#EXT-X-MAP")), None)

    blob = fetch(abspath(url, seg), limit=400_000)
    if not blob:
        raise Reject("empty segment")

    container = "ts" if blob[:1] == b"\x47" else "fmp4" if b"ftyp" in blob[:64] else "?"
    kinds = parse_pmt(blob) if container == "ts" else set()

    if container == "fmp4" and init:
        initb = fetch(abspath(url, init), limit=400_000)
        kinds = {name for cc, name in FOURCC.items() if cc in initb + blob}
    if not kinds and container == "?":
        # AES-128 encrypted TS or a CDN that hides the PMT: cannot prove it plays
        raise Reject("codec unknown")

    video = "H.264" if "H.264" in kinds else next((k for k in kinds if k in VIDEO.values()), "")
    audio = "AAC" if "AAC" in kinds else next((k for k in kinds if k in AUDIO.values()), "")

    if container == "?":
        raise Reject("container unknown")
    if video != "H.264":
        raise Reject("video %s" % (video or "missing"))
    if audio != "AAC":
        raise Reject("audio %s" % (audio or "missing"))
    return None


def read_brs(path):
    ext = open(path, encoding="utf-8").read()
    out = []
    for block in re.findall(r"ch = \{(.*?)\n    \}", ext, re.S):
        rec = {}
        for key in ("id", "title", "thumbnail", "url", "genre", "genreId", "description", "source", "language", "country"):
            m = re.search(r'%s: "(.*?)",?\n' % key, block + "\n")
            if m:
                rec[key] = m.group(1).replace('""', '"')
        if rec.get("url"):
            out.append(rec)
    return out


def esc(s):
    return str(s).replace('"', '""').replace("\r", " ").replace("\n", " ")


def write_brs(channels, path):
    out = ["' Auto-generated CXTv channel list (Roku-verified: H.264 + AAC).",
           "function CxtvChannelList() as Object", "    result = []"]
    for c in channels:
        out += [
            "    ch = {",
            '        id: "%s",' % esc(c.get("id", "")),
            '        title: "%s",' % esc(c.get("title", "")),
            '        thumbnail: "%s",' % esc(c.get("thumbnail", "")),
            '        url: "%s",' % esc(c["url"]),
            '        epgId: "",',
            '        genre: "%s",' % esc(c.get("genre", "tvshows")),
            '        genreId: "%s",' % esc(c.get("genreId", c.get("genre", "tvshows"))),
            '        language: "%s",' % esc(c.get("language", "")),
            '        country: "%s",' % esc(c.get("country", "")),
            "        chNo: 0,",
            '        description: "%s",' % esc(c.get("description", "")),
            '        source: "cxtv"',
            "    }",
            "    result.Push(ch)",
        ]
    out += ["    return result", "end function", ""]
    open(path, "w", encoding="utf-8", newline="\n").write("\n".join(out))


def write_m3u(channels, path):
    out = ["#EXTM3U"]
    for c in channels:
        out.append(
            '#EXTINF:-1 tvg-id="%s" tvg-logo="%s" tvg-language="%s" tvg-country="%s" group-title="%s",%s'
            % (esc(c.get("id", "")), esc(c.get("thumbnail", "")), esc(c.get("language", "")), esc(c.get("country", "")), esc(c.get("genre", "")), esc(c.get("title", "")))
        )
        out.append(c["url"])
    open(path, "w", encoding="utf-8", newline="\n").write("\n".join(out) + "\n")


SKIP = object()


def run_bounded(fn, items, workers, stall=120, label="verify"):
    """Threaded map that cannot hang: abandoned items stay SKIP (never a pass)."""
    global ABANDONED
    pool = concurrent.futures.ThreadPoolExecutor(max_workers=workers)
    futures = {pool.submit(fn, item): i for i, item in enumerate(items)}
    out = [SKIP] * len(items)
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
                    print("  %s watchdog: abandoning %d stuck checks after %ds"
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
                    out[idx] = type(e).__name__
                done_n += 1
    finally:
        for fut in pending:
            fut.cancel()
        pool.shutdown(wait=False)
    return out, done_n


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--workers", type=int, default=10)
    ap.add_argument("--report", default="")
    ap.add_argument("--m3u", default="")
    args = ap.parse_args()

    channels = read_brs(BRSPATH)
    if args.limit:
        channels = channels[: args.limit]
    print("verifying %d channels ..." % len(channels))

    keep, rejects, reasons = [], [], {}
    verdicts, checked = run_bounded(check, channels, args.workers, stall=120, label="verify")
    print("  checked %d/%d" % (checked, len(channels)))
    for ch, why in zip(channels, verdicts):
        if why is SKIP:
            why = "not checked (watchdog)"
        if why is None:
            keep.append(ch)
        else:
            rejects.append("%s\t%s\t%s" % (ch.get("title", ""), why, ch["url"]))
            reasons[why] = reasons.get(why, 0) + 1

    if args.limit:
        print("sample run: not writing %s" % BRSPATH)
    else:
        write_brs(keep, BRSPATH)
        print("wrote %s (%d channels)" % (BRSPATH, len(keep)))
        if args.m3u:
            write_m3u(keep, args.m3u)
            print("wrote %s" % args.m3u)

    if args.report:
        open(args.report, "w", encoding="utf-8", newline="\n").write("\n".join(rejects) + "\n")
        print("rejects -> %s" % args.report)

    print("\ndropped: %d" % len(rejects))
    for k, v in sorted(reasons.items(), key=lambda kv: -kv[1]):
        print("  %4d  %s" % (v, k))
    genres = {}
    for c in keep:
        genres[c.get("genre", "?")] = genres.get(c.get("genre", "?"), 0) + 1
    print("by genre:", dict(sorted(genres.items(), key=lambda kv: -kv[1])))

    if ABANDONED:
        # Stuck checker threads would be joined at interpreter exit; every
        # file is written, so leave now instead of hanging the run.
        sys.stdout.flush()
        sys.stderr.flush()
        os._exit(0)


if __name__ == "__main__":
    main()
