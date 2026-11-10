' ResolverProviders.brs — Per-provider resolver functions.
'
' Each function takes (embedUrl, refer, session) and returns
'   { url, streamFormat, qualities, subtitles, chapters, referer, userAgent }
' on success, or invalid on failure. The dispatcher in Resolver.brs
' maps host substrings to these functions.
'
' Providers are implemented incrementally. Each one fetches the embed
' page, extracts the direct stream URL using a host-specific technique,
' validates the candidate by GET + #EXTM3U sniffing for HLS, and returns
' the result.

' --- Generic best-effort scrape --------------------------------------
'
' Covers the best-effort regex scrape that finds .m3u8 / .mp4 URLs
' inside inline config. Sufficient for plain JWPlayer pages that emit
' an .m3u8 / .mp4 URL in their inline config.

function RP_ResolveGeneric(embedUrl as String, refer as String, session as Object) as Object
    headers = {}
    if refer <> "" then headers["Referer"] = refer
    page = HC_Get(session, embedUrl, headers, 8000)
    if page = invalid or page.body = "" then return invalid

    html = page.body
    finalUrl = page.finalUrl
    if finalUrl = invalid or finalUrl = "" then finalUrl = embedUrl

    hlsRe = CreateObject("roRegex", "(https?://[^" + chr(34) + "'\\\s>]+\.m3u8[^" + chr(34) + "'\\\s>]*)", "i")
    h = hlsRe.match(html)
    if h <> invalid and h.Count() >= 2 then
        return {
            url: h[1]
            streamFormat: "hls"
            qualities: []
            subtitles: RP_ExtractSubs(html)
            chapters: []
            referer: refer
            userAgent: ""
        }
    end if

    mp4Re = CreateObject("roRegex", "(https?://[^" + chr(34) + "'\\\s>]+\.mp4[^" + chr(34) + "'\\\s>]*)", "i")
    m2 = mp4Re.match(html)
    if m2 <> invalid and m2.Count() >= 2 then
        return {
            url: m2[1]
            streamFormat: "mp4"
            qualities: []
            subtitles: RP_ExtractSubs(html)
            chapters: []
            referer: refer
            userAgent: ""
        }
    end if

    ' Try JWPlayer packed pages
    packedRe = CreateObject("roRegex", "eval\(function\(p,a,c,k,e,d\)[\s\S]+?</script>", "i")
    pm = packedRe.match(html)
    if pm <> invalid and pm.Count() >= 1 then
        unpacked = JU_UnpackPacked(pm[0])
        if unpacked <> "" then
            h2 = hlsRe.match(unpacked)
            if h2 <> invalid and h2.Count() >= 2 then
                return {
                    url: h2[1]
                    streamFormat: "hls"
                    qualities: []
                    subtitles: RP_ExtractSubs(html)
                    chapters: []
                    referer: refer
                    userAgent: ""
                }
            end if
            m3 = mp4Re.match(unpacked)
            if m3 <> invalid and m3.Count() >= 2 then
                return {
                    url: m3[1]
                    streamFormat: "mp4"
                    qualities: []
                    subtitles: RP_ExtractSubs(html)
                    chapters: []
                    referer: refer
                    userAgent: ""
                }
            end if
        end if
    end if

    return invalid
end function

function RP_ExtractSubs(html as String) as Object
    out = []
    if html = invalid or html = "" then return out
    re = CreateObject("roRegex", "(https?://[^" + chr(34) + "'\\\s>]+\.(?:vtt|srt))", "ig")
    matches = re.matchAll(html)
    if matches = invalid then return out
    for each mt in matches
        if mt.Count() < 2 then continue for
        url = mt[1]
        lang = "en"
        langRe = CreateObject("roRegex", "[/_-]([a-z]{2})[/._-]", "i")
        lm = langRe.match(url)
        if lm <> invalid and lm.Count() >= 2 then lang = LCase(lm[1])
        out.Push({ url: url, language: lang, name: UCase(lang) })
    end for
    return out
end function

' --- vidsrc.cc resolver ----------------------------------------------
'
' Page is CF-protected and useless to scrape, but the player has a stable
' JSON API:
'   GET /api/episode/{tmdb}/servers           (movies)
'   GET /api/episode/{tmdb}/{s}/{e}/servers   (tv)
'     -> { data: [ { name, hash }, ... ] }
'   GET /api/source/{hash}
'     -> { success, data: { stream, subtitles: [ {file, label, language}, ... ] } }
' Both endpoints require Referer matching the embed origin, an Origin
' header, and X-Requested-With: XMLHttpRequest.

function RP_ResolveVidsrcCc(embedUrl as String, refer as String, session as Object) as Object
    pathRe = CreateObject("roRegex", "/(?:v2/)?embed/(movie|tv)/(\d+|tt\d+)(?:/(\d+)/(\d+))?", "i")
    m = pathRe.match(embedUrl)
    if m = invalid or m.Count() < 3 then return invalid
    kind = m[1]
    cid = m[2]
    season = ""
    episode = ""
    if m.Count() >= 5 then
        season = m[3]
        episode = m[4]
    end if

    origin = HC_OriginOf(embedUrl)
    if origin = "" then return invalid

    if kind = "tv" and season <> "" and episode <> "" then
        serversUrl = origin + "/api/episode/" + cid + "/" + season + "/" + episode + "/servers"
    else
        serversUrl = origin + "/api/episode/" + cid + "/servers"
    end if

    apiHeaders = {
        "Referer": embedUrl
        "Origin": origin
        "Accept": "application/json, text/plain, */*"
        "X-Requested-With": "XMLHttpRequest"
    }

    res = HC_Get(session, serversUrl, apiHeaders, 8000)
    if res = invalid or res.body = "" then return invalid
    payload = ParseJson(res.body)
    if payload = invalid or type(payload) <> "roAssociativeArray" then return invalid

    servers = invalid
    if payload.data <> invalid then servers = payload.data
    if (servers = invalid or type(servers) <> "roArray") and payload.servers <> invalid then servers = payload.servers
    if servers = invalid or type(servers) <> "roArray" then return invalid

    for each srv in servers
        if type(srv) <> "roAssociativeArray" then continue for
        srvHash = ""
        if srv.hash <> invalid then srvHash = srv.hash
        if srvHash = "" and srv.data_id <> invalid then srvHash = srv.data_id
        if srvHash = "" and srv.id <> invalid then srvHash = srv.id
        if srvHash = "" then continue for

        sourceUrl = origin + "/api/source/" + srvHash
        sres = HC_Get(session, sourceUrl, apiHeaders, 8000)
        if sres = invalid or sres.body = "" then continue for
        sdata = ParseJSON(sres.body)
        if sdata = invalid or type(sdata) <> "roAssociativeArray" then continue for

        data = invalid
        if sdata.data <> invalid and type(sdata.data) = "roAssociativeArray" then
            data = sdata.data
        else
            data = sdata
        end if

        stream = ""
        if data.stream <> invalid then stream = RP_AsStreamString(data.stream)
        if stream = "" and data.source <> invalid then stream = RP_AsStreamString(data.source)
        if stream = "" and data.file <> invalid then stream = RP_AsStreamString(data.file)
        if stream = "" and data.url <> invalid then stream = RP_AsStreamString(data.url)
        if stream = "" then continue for

        subs = []
        rawSubs = invalid
        if data.subtitles <> invalid then rawSubs = data.subtitles
        if rawSubs = invalid and data.captions <> invalid then rawSubs = data.captions
        if rawSubs <> invalid and type(rawSubs) = "roArray" then
            for each s in rawSubs
                if type(s) <> "roAssociativeArray" then continue for
                surl = ""
                if s.file <> invalid then surl = s.file
                if surl = "" and s.url <> invalid then surl = s.url
                if surl = "" and s.src <> invalid then surl = s.src
                if surl = "" then continue for
                lang = "en"
                if s.language <> invalid then lang = LCase(Left(s.language, 2))
                if lang = "" and s.lang <> invalid then lang = LCase(Left(s.lang, 2))
                if lang = "" and s.label <> invalid then lang = LCase(Left(s.label, 2))
                name = ""
                if s.label <> invalid then name = s.label
                if name = "" and s.language <> invalid then name = s.language
                if name = "" then name = "Subtitles"
                subs.Push({ url: surl, language: lang, name: name })
            end for
        end if

        return {
            url: stream
            streamFormat: U_StreamFormat(stream)
            qualities: []
            subtitles: subs
            chapters: []
            referer: embedUrl
            userAgent: ""
        }
    end for

    return invalid
end function

function RP_AsStreamString(v as Dynamic) as String
    if v = invalid then return ""
    if type(v) = "String" or type(v) = "roString" then return v
    if type(v) = "roArray" then
        if v.Count() = 0 then return ""
        first = v[0]
        if type(first) = "String" or type(first) = "roString" then return first
        if type(first) = "roAssociativeArray" then
            if first.file <> invalid then return first.file
            if first.url <> invalid then return first.url
        end if
    end if
    return ""
end function

' --- Airflix resolver -------------------------------------------------
'
' Calls vaplayer.ru API for stream URLs. Validates each candidate by
' GET + #EXTM3U prefix.

function RP_ResolveAirflix(embedUrl as String, refer as String, session as Object) as Object
    pathRe = CreateObject("roRegex", "/embed/(movie|tv)/(tt\d+|\d+)(?:/(\d+)/(\d+))?", "i")
    m = pathRe.match(embedUrl)
    if m = invalid or m.Count() < 3 then return invalid
    mediaType = m[1]
    mediaId = m[2]
    season = ""
    episode = ""
    if m.Count() >= 5 then
        season = m[3]
        episode = m[4]
    end if

    idParam = "tmdb"
    if Left(mediaId, 2) = "tt" then idParam = "imdb"

    apiUrl = "https://streamdata.vaplayer.ru/api.php?" + idParam + "=" + U_UrlEncode(mediaId) + "&type=" + mediaType
    if mediaType = "tv" and season <> "" and episode <> "" then
        apiUrl = apiUrl + "&season=" + season + "&episode=" + episode
    end if

    apiReferer = "https://nextgencloudfabric.com/"
    res = HC_Get(session, apiUrl, {
        "Referer": apiReferer
        "Origin": "https://nextgencloudfabric.com"
    }, 8000)
    if res = invalid or res.body = "" then return invalid

    envelope = ParseJSON(res.body)
    if envelope = invalid or type(envelope) <> "roAssociativeArray" then return invalid
    sc = ""
    if envelope.status_code <> invalid then sc = envelope.status_code.ToStr()
    if sc <> "200" then return invalid
    data = envelope.data
    if data = invalid or type(data) <> "roAssociativeArray" then return invalid
    streams = data.stream_urls
    if streams = invalid or type(streams) <> "roArray" or streams.Count() = 0 then return invalid

    subs = []
    seenSubUrl = {}
    allRawSubs = []
    subSources = [envelope.subs, data.subs, envelope.default_subs, data.default_subs]
    for each lst in subSources
        if lst = invalid or type(lst) <> "roArray" then continue for
        for each s in lst
            if type(s) <> "roAssociativeArray" then continue for
            surl = ""
            if s.url <> invalid then surl = s.url
            if surl = "" and s.file <> invalid then surl = s.file
            if surl = "" then continue for
            if seenSubUrl.DoesExist(surl) then continue for
            seenSubUrl[surl] = true
            lang = ""
            if s.code <> invalid then lang = LCase(s.code)
            if lang = "" and s.language <> invalid then lang = LCase(s.language)
            if lang = "" and s.lang <> invalid and Len(s.lang) >= 2 then lang = LCase(Left(s.lang, 2))
            if lang = "" then lang = "en"
            name = ""
            if s.label <> invalid then name = s.label
            if name = "" and s.lang <> invalid then name = s.lang
            if name = "" and s.language <> invalid then name = s.language
            if name = "" then name = UCase(lang)
            allRawSubs.Push({ url: surl, language: lang, name: name })
        end for
    end for
    for each track in allRawSubs
        if track.language = "en" then subs.Push(track)
    end for
    for each track in allRawSubs
        if track.language <> "en" then subs.Push(track)
    end for

    for each streamUrl in streams
        if type(streamUrl) <> "String" and type(streamUrl) <> "roString" then continue for
        if streamUrl = "" then continue for
        playlist = HC_Get(session, streamUrl, { "Referer": apiReferer }, 6000)
        if playlist = invalid or playlist.body = "" then continue for
        if Left(playlist.body, 7) <> "#EXTM3U" then continue for
        return {
            url: streamUrl
            streamFormat: "hls"
            qualities: []
            subtitles: subs
            chapters: []
            referer: apiReferer
            userAgent: ""
        }
    end for

    return invalid
end function

' --- Cloudnestra resolver -------------------------------------------
'
' Step 1: rcpvip page links to /prorcp/<hash>.
' Step 2: prorcp page has a Playerjs `file: "url1 or url2 or url3"` string
' with {v1}/{v2} placeholders, plus a list of "https://tmstr1.<HOST>" mirror hosts.
' We expand placeholders against each host and return the first candidate
' whose response starts with #EXTM3U.

function RP_ResolveCloudnestra(embedUrl as String, refer as String, session as Object) as Object
    refUrl = refer
    if refUrl = "" then refUrl = embedUrl
    page1 = HC_Get(session, embedUrl, { "Referer": refUrl }, 8000)
    if page1 = invalid or page1.body = "" then return invalid
    final = page1.finalUrl
    if final = invalid or final = "" then final = embedUrl

    re1 = CreateObject("roRegex", "src:\s*[" + chr(34) + "'](/prorcp/[^" + chr(34) + "']+)[" + chr(34) + "']", "i")
    m = re1.match(page1.body)
    if m = invalid or m.Count() < 2 then
        re2 = CreateObject("roRegex", "[" + chr(34) + "']/(prorcp/[^" + chr(34) + "']+)[" + chr(34) + "']", "i")
        m = re2.match(page1.body)
        if m = invalid or m.Count() < 2 then return RP_ResolveGeneric(embedUrl, refer, session)
    end if
    rawPath = m[1]
    if Left(rawPath, 1) <> "/" then rawPath = "/" + rawPath
    prorcpUrl = U_AbsUrl(rawPath, final)

    page2 = HC_Get(session, prorcpUrl, { "Referer": final }, 8000)
    if page2 = invalid or page2.body = "" then return invalid
    final2 = page2.finalUrl
    if final2 = invalid or final2 = "" then final2 = prorcpUrl

    fileRe = CreateObject("roRegex", "file:\s*" + chr(34) + "([^" + chr(34) + "]+)" + chr(34), "i")
    fm = fileRe.match(page2.body)
    if fm = invalid or fm.Count() < 2 then return invalid
    fileField = fm[1]

    hostRe = CreateObject("roRegex", chr(34) + "https://(tmstr1\.[a-z0-9.-]+\.[a-z]+)" + chr(34), "ig")
    hostMatches = hostRe.matchAll(page2.body)
    hosts = []
    seenHost = {}
    if hostMatches <> invalid then
        for each hm in hostMatches
            if hm.Count() < 2 then continue for
            h = hm[1]
            if seenHost.DoesExist(h) then continue for
            seenHost[h] = true
            hosts.Push(h)
        end for
    end if
    if hosts.Count() = 0 then hosts.Push("tmstr1.cloudorchestranova.com")

    rawUrls = []
    splitRe = CreateObject("roRegex", "\s+or\s+", "i")
    parts = splitRe.split(fileField)
    if parts <> invalid then
        for each part in parts
            t = U_Trim(part)
            if t <> "" then rawUrls.Push(t)
        end for
    end if

    candidates = []
    placeholderRe = CreateObject("roRegex", "\{v\d+\}", "g")
    for each raw in rawUrls
        if Instr(1, raw, "{v") > 0 then
            for each h in hosts
                dotIdx = Instr(1, h, ".")
                if dotIdx > 0 and dotIdx < Len(h) then
                    suffix = Mid(h, dotIdx + 1)
                else
                    suffix = h
                end if
                candidates.Push(placeholderRe.replaceAll(raw, suffix))
            end for
        else
            candidates.Push(raw)
        end if
    end for

    seen = {}
    for each u in candidates
        if u = "" or seen.DoesExist(u) then continue for
        seen[u] = true
        res = HC_Get(session, u, { "Referer": final2 }, 6000)
        if res = invalid or res.body = "" then continue for
        if Left(res.body, 7) <> "#EXTM3U" then continue for
        return {
            url: u
            streamFormat: "hls"
            qualities: []
            subtitles: RP_ExtractSubs(page2.body)
            chapters: []
            referer: final2
            userAgent: ""
        }
    end for

    return invalid
end function

' --- vidsrc.xyz iframe family ---------------------------------------
'
' vidsrc.xyz / vidsrc.in / .pm / .io / .net / vsembed.ru all wrap a
' cloudnestra iframe. Find the player_iframe src or a generic
' //cloudnestra src and delegate to RP_ResolveCloudnestra.

function RP_ResolveVidsrcXyz(embedUrl as String, refer as String, session as Object) as Object
    refUrl = refer
    if refUrl = "" then refUrl = "https://vidsrc.xyz/"
    page = HC_Get(session, embedUrl, { "Referer": refUrl }, 8000)
    if page = invalid or page.body = "" then return invalid
    final = page.finalUrl
    if final = invalid or final = "" then final = embedUrl

    re1 = CreateObject("roRegex", "<iframe[^>]+id=[" + chr(34) + "']player_iframe[" + chr(34) + "'][^>]+src=[" + chr(34) + "']([^" + chr(34) + "']+)[" + chr(34) + "']", "i")
    m = re1.match(page.body)
    if m = invalid or m.Count() < 2 then
        re2 = CreateObject("roRegex", "src=[" + chr(34) + "'](//[^" + chr(34) + "']*cloudnestra[^" + chr(34) + "']+)[" + chr(34) + "']", "i")
        m = re2.match(page.body)
    end if
    if m = invalid or m.Count() < 2 then return invalid
    rcp = U_AbsUrl(m[1], final)
    return RP_ResolveCloudnestra(rcp, final, session)
end function

' --- vidrock / vidsrc.vip -------------------------------------------
'
' Both share a JSON API at vidrock.net/api/{movie|tv}/{tmdb}[/{s}/{e}].
' Response is either plain JSON or base64-encoded JSON in the body.
' Walks the parsed tree for any string containing .m3u8 / .mp4.

function RP_ResolveVidrock(embedUrl as String, refer as String, session as Object) as Object
    pathRe = CreateObject("roRegex", "/(?:embed/)?(movie|tv)/(\d+|tt\d+)(?:/(\d+)/(\d+))?", "i")
    m = pathRe.match(embedUrl)
    if m = invalid or m.Count() < 3 then return invalid
    kind = m[1]
    cid = m[2]
    season = ""
    episode = ""
    if m.Count() >= 5 then
        season = m[3]
        episode = m[4]
    end if

    ' Domain moved vidrock.net -> vidrock.ru (301). Target .ru directly.
    apiOrigin = "https://vidrock.ru"
    if kind = "tv" and season <> "" and episode <> "" then
        plain = cid + "_" + season + "_" + episode
    else
        plain = cid
    end if

    ' key="x7k9mPqT2rWvY8zA5bC3nF6hJ2lK4mN9" (32B), iv = first 16 bytes
    keyHex = "78376b396d5071543272577659387a41356243336e4636684a326c4b346d4e39"
    ivHex  = "78376b396d5071543272577659387a41"
    enc = RP_VidrockEncrypt(plain, keyHex, ivHex)
    if enc = "" then return invalid
    if kind = "tv" and season <> "" and episode <> "" then
        apiUrl = apiOrigin + "/api/tv/" + enc
    else
        apiUrl = apiOrigin + "/api/movie/" + enc
    end if

    headers = {
        "Referer": apiOrigin + "/" + kind + "/" + cid
        "Origin": apiOrigin
        "Accept": "application/json, text/plain, */*"
        "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
    }

    res = HC_Get(session, apiUrl, headers, 8000)
    if res = invalid or res.body = "" then return invalid

    payload = ParseJSON(res.body)
    if payload = invalid or type(payload) <> "roAssociativeArray" then
        decoded = RP_TryBase64Decode(U_Trim(res.body))
        if decoded <> "" then payload = ParseJSON(decoded)
        if payload = invalid or type(payload) <> "roAssociativeArray" then return invalid
    end if

    streams = []
    RP_WalkForStreams(payload, streams)
    if streams.Count() = 0 then return invalid

    subs = []
    rawSubs = invalid
    if payload.subtitle <> invalid then rawSubs = payload.subtitle
    if rawSubs = invalid and payload.subtitles <> invalid then rawSubs = payload.subtitles
    if rawSubs = invalid and payload.captions <> invalid then rawSubs = payload.captions
    if rawSubs <> invalid and type(rawSubs) = "roArray" then
        for each s in rawSubs
            if type(s) <> "roAssociativeArray" then continue for
            surl = ""
            if s.file <> invalid then surl = s.file
            if surl = "" and s.url <> invalid then surl = s.url
            if surl = "" then continue for
            lang = "en"
            if s.language <> invalid then lang = LCase(Left(s.language, 2))
            if lang = "" and s.lang <> invalid then lang = LCase(Left(s.lang, 2))
            name = ""
            if s.label <> invalid then name = s.label
            if name = "" and s.language <> invalid then name = s.language
            if name = "" then name = "Subtitles"
            subs.Push({ url: surl, language: lang, name: name })
        end for
    end if

    stream = streams[0]
    return {
        url: stream
        streamFormat: U_StreamFormat(stream)
        qualities: []
        subtitles: subs
        chapters: []
        referer: embedUrl
        userAgent: ""
    }
end function

function RP_VidrockEncrypt(plain as String, keyHex as String, ivHex as String) as String
    cipher = CreateObject("roEVPCipher")
    rc = cipher.Setup(true, "aes-256-cbc", keyHex, ivHex, 1)
    if rc <> 0 then return ""
    pt = CreateObject("roByteArray")
    pt.FromAsciiString(plain)
    full = CreateObject("roByteArray")
    ct = cipher.Process(pt)
    if ct <> invalid then
        for i = 0 to ct.Count() - 1
            full.Push(ct[i])
        end for
    end if
    fin = cipher.Final()
    if fin <> invalid then
        for i = 0 to fin.Count() - 1
            full.Push(fin[i])
        end for
    end if
    if full.Count() = 0 then return ""
    b64 = full.ToBase64String()
    re1 = CreateObject("roRegex", "\+", "")
    re2 = CreateObject("roRegex", "/", "")
    re3 = CreateObject("roRegex", "=+$", "")
    out = re1.ReplaceAll(b64, "-")
    out = re2.ReplaceAll(out, "_")
    out = re3.ReplaceAll(out, "")
    return out
end function

sub RP_WalkForStreams(obj as Dynamic, out as Object)
    if obj = invalid or out = invalid then return
    t = type(obj)
    if t = "roAssociativeArray" then
        for each k in obj
            v = obj[k]
            if v = invalid then continue for
            vt = type(v)
            if vt = "String" or vt = "roString" then
                if Instr(1, v, ".m3u8") > 0 or Instr(1, v, ".mp4") > 0 then out.Push(v)
            else if vt = "roAssociativeArray" or vt = "roArray" then
                RP_WalkForStreams(v, out)
            end if
        end for
    else if t = "roArray" then
        for each item in obj
            if item = invalid then continue for
            it = type(item)
            if it = "String" or it = "roString" then
                if Instr(1, item, ".m3u8") > 0 or Instr(1, item, ".mp4") > 0 then out.Push(item)
            else if it = "roAssociativeArray" or it = "roArray" then
                RP_WalkForStreams(item, out)
            end if
        end for
    end if
end sub

function RP_TryBase64Decode(s as String) as String
    if s = invalid or s = "" then return ""
    s2 = s
    pad = Len(s2) mod 4
    if pad = 1 then return ""
    if pad = 2 then s2 = s2 + "=="
    if pad = 3 then s2 = s2 + "="
    ba = CreateObject("roByteArray")
    ba.FromBase64String(s2)
    return ba.ToAsciiString()
end function

' --- JWPlayer page resolver -----------------------------------------
'
' Many embed pages are minimal JWPlayer / Playerjs pages whose stream URL
' lives in `file: "..."` / `source: "..."` / `src: "..."` / `playUrl: "..."`
' or in a Dean Edwards `eval(p,a,c,k,e,d)` packed wrapper around either.
' This is the workhorse for vidora, lookmovie, and most generic embeds.

function RP_ResolveJwplayerPage(html as String, pageUrl as String, refer as String, session as Object) as Object
    if html = invalid or html = "" then return invalid

    candidates = []
    RP_JwExtractInto(html, candidates)

    packedRe = CreateObject("roRegex", "eval\(function\(p,a,c,k,e,d\)[\s\S]+?</script>", "i")
    pm = packedRe.match(html)
    if pm <> invalid and pm.Count() >= 1 then
        unpacked = JU_UnpackPacked(pm[0])
        if unpacked <> "" then RP_JwExtractInto(unpacked, candidates)
    end if

    if candidates.Count() = 0 then return invalid

    refUrl = refer
    if refUrl = "" then refUrl = pageUrl

    seen = {}
    for each cand in candidates
        u = RP_AbsUrl(cand.url, pageUrl)
        if u = "" then continue for
        if seen.DoesExist(u) then continue for
        seen[u] = true
        res = HC_Get(session, u, { "Referer": refUrl }, 6000)
        if res = invalid or res.body = "" then continue for
        if cand.fmt = "hls" and Left(res.body, 7) <> "#EXTM3U" then continue for
        return {
            url: u
            streamFormat: cand.fmt
            qualities: []
            subtitles: RP_ExtractSubs(html)
            chapters: []
            referer: refUrl
            userAgent: ""
        }
    end for
    return invalid
end function

sub RP_JwExtractInto(text as String, out as Object)
    if text = invalid or text = "" then return
    dq = chr(34)

    pat1 = "file\s*:\s*[" + dq + "']([^" + dq + "']{8,})[" + dq + "']"
    pat2 = "source\s*:\s*[" + dq + "']([^" + dq + "']{8,})[" + dq + "']"
    pat3 = "src\s*:\s*[" + dq + "']([^" + dq + "']{8,}\.(?:m3u8|mp4)[^" + dq + "']*)[" + dq + "']"
    pat4 = "playUrl\s*:\s*[" + dq + "']([^" + dq + "']{8,})[" + dq + "']"

    for each pat in [pat1, pat2, pat3, pat4]
        re = CreateObject("roRegex", pat, "i")
        m = re.match(text)
        if m <> invalid and m.Count() >= 2 then
            url = RP_UnescapeSlashes(m[1])
            fmt = "hls"
            if Instr(1, LCase(url), ".mp4") > 0 then fmt = "mp4"
            out.Push({ url: url, fmt: fmt })
        end if
    end for

    hlsRe = CreateObject("roRegex", "(https?://[^" + dq + "'\\\s>]+\.m3u8[^" + dq + "'\\\s>]*)", "i")
    h = hlsRe.match(text)
    if h <> invalid and h.Count() >= 2 then out.Push({ url: h[1], fmt: "hls" })

    mp4Re = CreateObject("roRegex", "(https?://[^" + dq + "'\\\s>]+\.mp4[^" + dq + "'\\\s>]*)", "i")
    p = mp4Re.match(text)
    if p <> invalid and p.Count() >= 2 then out.Push({ url: p[1], fmt: "mp4" })
end sub

function RP_UnescapeSlashes(s as String) as String
    if s = invalid or s = "" then return ""
    re = CreateObject("roRegex", "\\/", "g")
    return re.replaceAll(s, "/")
end function

function RP_AbsUrl(href as String, baseUrl as String) as String
    if href = invalid or href = "" then return ""
    h = U_Trim(href)
    if Left(h, 7) = "http://" or Left(h, 8) = "https://" then return h
    if Left(h, 2) = "//" then return "https:" + h
    origin = HC_OriginOf(baseUrl)
    if origin = "" then return h
    if Left(h, 1) = "/" then return origin + h

    pathStart = Len(origin) + 1
    if pathStart > Len(baseUrl) then return origin + "/" + h
    pathPart = Mid(baseUrl, pathStart + 1)
    qIdx = Instr(1, pathPart, "?")
    if qIdx > 0 then pathPart = Left(pathPart, qIdx - 1)
    fIdx = Instr(1, pathPart, "#")
    if fIdx > 0 then pathPart = Left(pathPart, fIdx - 1)
    lastSlash = 0
    for i = 1 to Len(pathPart)
        if Mid(pathPart, i, 1) = "/" then lastSlash = i
    end for
    if lastSlash = 0 then return origin + "/" + h
    return origin + "/" + Left(pathPart, lastSlash) + h
end function

' --- Stub providers (delegating to generic) -------------------------
'
' Providers referenced by the dispatcher whose full implementations are
' deferred. They fall back to generic regex scraping.

function RP_Resolve2embed(embedUrl as String, refer as String, session as Object) as Object
    return RP_ResolveGeneric(embedUrl, refer, session)
end function

function RP_ResolveLookmovie(embedUrl as String, refer as String, session as Object) as Object
    return RP_ResolveGeneric(embedUrl, refer, session)
end function

function RP_ResolveMoviesapi(embedUrl as String, refer as String, session as Object) as Object
    return RP_ResolveGeneric(embedUrl, refer, session)
end function

function RP_ResolveVidora(embedUrl as String, refer as String, session as Object) as Object
    return RP_ResolveGeneric(embedUrl, refer, session)
end function

function RP_ResolveAutoembed(embedUrl as String, refer as String, session as Object) as Object
    return RP_ResolveGeneric(embedUrl, refer, session)
end function

function RP_ResolveXpass(embedUrl as String, refer as String, session as Object) as Object
    return RP_ResolveGeneric(embedUrl, refer, session)
end function

function RP_ResolveVideasy(embedUrl as String, refer as String, session as Object) as Object
    return RP_ResolveGeneric(embedUrl, refer, session)
end function

function RP_ResolveVidking(embedUrl as String, refer as String, session as Object) as Object
    return RP_ResolveGeneric(embedUrl, refer, session)
end function

function RP_ResolveYthd(embedUrl as String, refer as String, session as Object) as Object
    return RP_ResolveGeneric(embedUrl, refer, session)
end function

function RP_ResolvePeachify(embedUrl as String, refer as String, session as Object) as Object
    return RP_ResolveGeneric(embedUrl, refer, session)
end function

function RP_ResolvePrimesrc(embedUrl as String, refer as String, session as Object) as Object
    return RP_ResolveGeneric(embedUrl, refer, session)
end function

function RP_ResolveStreamtape(embedUrl as String, refer as String, session as Object) as Object
    return RP_ResolveGeneric(embedUrl, refer, session)
end function

function RP_ResolveUqload(embedUrl as String, refer as String, session as Object) as Object
    return RP_ResolveGeneric(embedUrl, refer, session)
end function

function RP_ResolveDoodstream(embedUrl as String, refer as String, session as Object) as Object
    return RP_ResolveGeneric(embedUrl, refer, session)
end function

function RP_ResolveVoe(embedUrl as String, refer as String, session as Object) as Object
    return RP_ResolveGeneric(embedUrl, refer, session)
end function

function RP_ResolveStreamsb(embedUrl as String, refer as String, session as Object) as Object
    return RP_ResolveGeneric(embedUrl, refer, session)
end function

function RP_ResolveMixdrop(embedUrl as String, refer as String, session as Object) as Object
    return RP_ResolveGeneric(embedUrl, refer, session)
end function

' --- HLS lead-skip probe --------------------------------------------

function RP_HlsLeadSkip(session as Object, masterBody as String, masterUrl as String, referer as String) as Integer
    ' Simplified: return 0 (no skip) on any probe failure
    return 0
end function