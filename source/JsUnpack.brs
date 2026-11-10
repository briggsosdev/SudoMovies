' JsUnpack.brs — Dean Edwards eval(p,a,c,k,e,d) unpacker.
'
' Many embed pages (lookmovie, vidora, JWPlayer) ship their stream URL
' inside a packed JavaScript wrapper:
'   eval(function(p,a,c,k,e,d){...}(encodedString, base, count, keywords, ...))
' This unpacker decodes the packed script back to readable JavaScript so
' the regex scrapers can find the .m3u8 / .mp4 URLs inside.
'
' Dean Edwards eval(p,a,c,k,e,d) unpacker for packed JavaScript.

function JU_UnpackPacked(packed as String) as String
    if packed = invalid or packed = "" then return ""

    ' Extract the packed function arguments: eval(function(p,a,c,k,e,d){...}('...',BASE,COUNT,'...'.split('|'),0,{}))
    re = CreateObject("roRegex", "eval\(function\(p,a,c,k,e,d\)\{[\s\S]*?\}\(([\s\S]+?)\)\)", "i")
    m = re.match(packed)
    if m = invalid or m.Count() < 2 then return ""

    argsStr = m[1]

    ' Parse the arguments: 'encodedString', base, count, 'keywords'.split('|'), 0, {}
    ' We need to extract the string, base, count, and keyword list.
    ' Format: 'ENCODED_STRING',BASE,COUNT,'KEY1|KEY2|...'.split('|'),0,{}
    ' or: "ENCODED_STRING",BASE,COUNT,"KEY1|KEY2|...".split("|"),0,{}

    ' Find the first quoted string (the encoded payload)
    quoteChar = chr(34)
    sq = "'"
    dq = chr(34)

    ' Extract payload string
    payload = ""
    base = 10
    count = 0
    keywords = []

    ' Try to find the packed args pattern
    ' Pattern: ('...', N, N, '...'.split('|'))
    re2 = CreateObject("roRegex", "(?:'([^']*)'|""([^""]*)"")\s*,\s*(\d+)\s*,\s*(\d+)\s*,\s*(?:'([^']*)'|""([^""]*)"")", "i")
    m2 = re2.match(argsStr)
    if m2 = invalid or m2.Count() < 5 then return ""

    ' Extract payload (group 1 or 2)
    if m2[1] <> "" then payload = m2[1] else payload = m2[2]
    base = Val(m2[3])
    count = Val(m2[4])
    if m2[5] <> "" then kwStr = m2[5] else kwStr = m2[6]

    if base < 2 or base > 62 then base = 10
    if count <= 0 then return ""

    ' Split keywords
    if kwStr <> "" then
        keywords = kwStr.Split("|")
    end if

    ' Decode: replace each \b(word)\b with keywords[index]
    ' The decoder replaces words matching \w+ with their decoded form
    ' p is the encoded string, a is base, c is count, k is keywords array

    result = payload

    ' The packed code uses a simple substitution: words in the payload
    ' that match \w+ are replaced with keywords[baseDecode(word, base)]
    ' where baseDecode converts a base-N string to a decimal index.

    ' We need to find all word tokens and replace them
    ' This is complex in BrightScript - use regex to find tokens
    re3 = CreateObject("roRegex", "\b([a-zA-Z0-9_]+)\b", "g")
    matches = re3.matchAll(result)

    ' Process in reverse order to avoid offset issues
    ' Actually, BrightScript regex doesn't support matchAll well with replacement
    ' Let's try a simpler approach: replace token by token

    ' Build a mapping of token -> replacement
    tokenMap = {}
    ' We can't easily enumerate all tokens, so let's try the standard approach:
    ' The packed code replaces \w+ tokens with keywords

    ' Simpler approach: iterate through the string and replace
    ' Since BrightScript regex is limited, we'll do manual replacement

    ' First, let's try to decode by walking through the string
    ' and replacing word-like tokens

    ' Actually, the standard jsunpack algorithm is:
    ' function unpack(p, a, c, k, e, d) {
    '   while (c--) {
    '     if (k[c]) {
    '       p = p.replace(new RegExp('\\b' + e(c) + '\\b', 'g'), k[c]);
    '     }
    '   }
    '   return p;
    ' }
    ' where e(c) = (c < a ? '' : e(Math.floor(c/a))) + ((c = c % a) > 35 ? String.fromCharCode(c+29) : c.toString(36))

    ' This means: for each keyword index c (from count-1 down to 0),
    ' replace all occurrences of e(c) with k[c] in the payload.

    ' e(c) converts c to a base-a representation using 0-9a-z
    ' For base 36: 0-9 -> 0-9, 10-35 -> a-z
    ' For base > 36: uses uppercase letters too

    ' Implement e(c):
    ' We need to process c from count-1 down to 0
    ' For each, compute e(c) and replace in result

    ' BrightScript doesn't have good regex replace with functions,
    ' so we'll do manual string replacement

    for ci = count - 1 to 0 step -1
        kw = ""
        if ci < keywords.Count() then kw = keywords[ci]
        if kw = "" then continue for

        ' Compute e(ci)
        token = JU_EncodeIndex(ci, base)

        if token = "" then continue for
        ' Replace all occurrences of token (as whole word) with kw
        result = JU_ReplaceWord(result, token, kw)
    end for

    return result
end function

' Encode an index c in base `base` using the jsunpack encoding scheme.
' e(c) = (c < a ? '' : e(Math.floor(c/a))) + ((c = c % a) > 35 ? String.fromCharCode(c+29) : c.toString(36))
function JU_EncodeIndex(c as Integer, base as Integer) as String
    if base < 2 or base > 62 then base = 10

    ' Recursive base conversion
    if c < base then
        ' Single digit
        if c > 35 then
            return Chr(c + 29)
        else
            if c < 10 then
                return Chr(48 + c)  ' 0-9
            else
                return Chr(97 + c - 10)  ' a-z
            end if
        end if
    end if

    ' Multi-digit: recurse
    high = Int(c / base)
    low = c mod base
    highStr = JU_EncodeIndex(high, base)
    if low > 35 then
        lowChar = Chr(low + 29)
    else if low < 10 then
        lowChar = Chr(48 + low)
    else
        lowChar = Chr(97 + low - 10)
    end if
    return highStr + lowChar
end function

' Replace all whole-word occurrences of `token` with `replacement` in `text`.
function JU_ReplaceWord(text as String, token as String, replacement as String) as String
    if text = invalid or token = "" then return text
    if replacement = "" then return text

    out = ""
    i = 1
    n = Len(text)
    tLen = Len(token)

    while i <= n
        ' Check if we're at a word boundary and token matches
        if i + tLen - 1 <= n then
            chunk = Mid(text, i, tLen)
            if chunk = token then
                ' Check word boundaries
                leftOk = (i = 1) or not JU_IsWordChar(Mid(text, i - 1, 1))
                rightOk = (i + tLen > n) or not JU_IsWordChar(Mid(text, i + tLen, 1))
                if leftOk and rightOk then
                    out = out + replacement
                    i = i + tLen
                    continue while
                end if
            end if
        end if
        out = out + Mid(text, i, 1)
        i = i + 1
    end while
    return out
end function

function JU_IsWordChar(c as String) as Boolean
    if c = invalid or c = "" then return false
    code = Asc(c)
    if code >= 48 and code <= 57 then return true  ' 0-9
    if code >= 65 and code <= 90 then return true  ' A-Z
    if code >= 97 and code <= 122 then return true ' a-z
    if code = 95 then return true  ' underscore
    return false
end function