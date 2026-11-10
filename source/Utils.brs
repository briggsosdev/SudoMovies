' Utils.brs — shared string, URL, and registry helpers for the resolver.
'
' Mirrors HydraHD's Utils.brs. Provides URL parsing, regex helpers,
' string manipulation, and base64 utilities used across the resolver.

' --- URL helpers ------------------------------------------------------

function U_LooksHls(url as String) as Boolean
    if url = invalid or url = "" then return false
    return Instr(1, LCase(url), ".m3u8") > 0
end function

function U_LooksMp4(url as String) as Boolean
    if url = invalid or url = "" then return false
    return Instr(1, LCase(url), ".mp4") > 0
end function

function U_StreamFormat(url as String) as String
    if url = invalid or url = "" then return "hls"
    l = LCase(url)
    if Instr(1, l, ".mp4") > 0 then return "mp4"
    if Instr(1, l, ".m3u8") > 0 then return "hls"
    if Instr(1, l, ".mpd") > 0 then return "dash"
    return "hls"
end function

function U_AbsUrl(href as String, baseUrl as String) as String
    if href = invalid or href = "" then return ""
    h = U_Trim(href)
    if Left(h, 7) = "http://" or Left(h, 8) = "https://" then return h
    if Left(h, 2) = "//" then return "https:" + h
    origin = HC_OriginOf(baseUrl)
    if origin = "" then return h
    if Left(h, 1) = "/" then return origin + h
    ' Path-relative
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

function U_Trim(s as String) as String
    if s = invalid then return ""
    return s.Trim()
end function

function U_UrlEncode(s as String) as String
    if s = invalid then return ""
    out = ""
    for i = 1 to s.Len()
        c = Mid(s, i, 1)
        if Instr(1, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~", c) > 0 then
            out = out + c
        else
            out = out + "%" + U_ByteToHex(Asc(c))
        end if
    end for
    return out
end function

function U_ByteToHex(b as Integer) as String
    digits = "0123456789ABCDEF"
    v = b
    if v < 0 then v = 0
    if v > 255 then v = 255
    hi = Int(v / 16)
    lo = v - (hi * 16)
    return Mid(digits, hi + 1, 1) + Mid(digits, lo + 1, 1)
end function

function U_HtmlDecode(s as String) as String
    if s = invalid or s = "" then return ""
    out = s
    out = U_ReplaceAll(out, "&amp;", "&")
    out = U_ReplaceAll(out, "&lt;", "<")
    out = U_ReplaceAll(out, "&gt;", ">")
    out = U_ReplaceAll(out, "&quot;", chr(34))
    out = U_ReplaceAll(out, "&#39;", "'")
    out = U_ReplaceAll(out, "&nbsp;", " ")
    return out
end function

function U_ReplaceAll(s as String, find as String, repl as String) as String
    if s = invalid or find = "" then return s
    out = s
    idx = Instr(1, out, find)
    while idx > 0
        out = Left(out, idx - 1) + repl + Mid(out, idx + Len(find))
        idx = Instr(idx + Len(repl), out, find)
    end while
    return out
end function

function U_CatalogUrl(url as String) as String
    if url = invalid or url = "" then return ""
    ' Return base URL without path
    origin = HC_OriginOf(url)
    if origin = "" then return url
    return origin + "/"
end function

function U_InStr(haystack as String, needle as String) as Integer
    if haystack = invalid or needle = invalid then return 0
    return Instr(1, haystack, needle)
end function