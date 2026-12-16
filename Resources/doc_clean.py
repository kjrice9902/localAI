# Runs inside the sandbox, before the Word/RTF reader. Word and RTF can mark text
# "hidden" (Font > Hidden): it doesn't show on screen or paper, but a plain text
# reader would still hand it to the model. This empties every hidden run and
# writes a cleaned copy (same for OpenDocument .odt files). Text made invisible
# another way (white or background-coloured, tiny, squeezed, a text box's
# duplicate copy, LibreOffice hidden fields) is cut the same way.
# A file this scanner can't read exactly the way Word / LibreOffice would
# (comments or CDATA in Word parts, another text encoding, entity tricks,
# broken nesting) is refused with exit code 5: "can't check, don't read".
# Usage: doc_clean.py in.docx|in.rtf|in.odt out  -> prints {"hidden": N}
import json, re, sys, zipfile

MAIN = (b"http://schemas.openxmlformats.org/wordprocessingml/2006/main", b"http://purl.oclc.org/ooxml/wordprocessingml/main")
MC = b"http://schemas.openxmlformats.org/markup-compatibility/2006"
# Namespaces Word understands: an mc:Choice that needs only these is the branch Word shows.
KNOWN = frozenset(MAIN + (
    b"http://schemas.microsoft.com/office/word/2010/wordprocessingShape",
    b"http://schemas.microsoft.com/office/word/2010/wordprocessingGroup",
    b"http://schemas.microsoft.com/office/word/2010/wordprocessingCanvas",
    b"http://schemas.microsoft.com/office/word/2010/wordprocessingInk",
    b"http://schemas.microsoft.com/office/word/2010/wordprocessingDrawing",
    b"http://schemas.microsoft.com/office/word/2010/wordml",
    b"http://schemas.microsoft.com/office/word/2012/wordml",
    b"http://schemas.microsoft.com/office/word/2015/wordml/symex",
    b"http://schemas.microsoft.com/office/word/2016/wordml/cid",
    b"http://schemas.microsoft.com/office/word/2018/wordml",
    b"http://schemas.microsoft.com/office/word/2018/wordml/cex",
    b"http://schemas.microsoft.com/office/word/2020/wordml/sdtdatahash",
    b"http://schemas.microsoft.com/office/word/2023/wordml/word16du",
    b"http://schemas.microsoft.com/office/word/2024/wordml/sdtformatlock",
    b"http://schemas.microsoft.com/office/drawing/2010/main",
    b"http://schemas.microsoft.com/office/drawing/2014/chartex",
    b"http://schemas.microsoft.com/office/drawing/2016/ink",
    b"http://schemas.microsoft.com/office/drawing/2017/model3d",
    b"http://schemas.microsoft.com/office/2019/extlst",
))
HIDE = (b"vanish", b"specVanish", b"webHidden")
TEXT = (b"t", b"delText", b"instrText")
REFUSE = 5


def refuse():
    raise SystemExit(REFUSE)


# ------------------------------------------------------------------ XML basics
XMLNS = re.compile(rb"xmlns(?::([^\s=\"'<>/]*))?\s*=\s*(?:\"([^\"]*)\"|'([^']*)')")
NAME_OK = re.compile(rb"[A-Za-z_][\w.\-]*\Z")
ENT = re.compile(rb"&(#x[0-9A-Fa-f]{1,6}|#[0-9]{1,7}|[A-Za-z]{1,8});")
ENT_NAMES = {b"amp": b"&", b"lt": b"<", b"gt": b">", b"quot": b'"', b"apos": b"'"}
# One tag or processing instruction, attributes in strict XML form. Anything else that
# starts with "<" is not matched, and the scanners refuse a part with an unmatched "<".
WTOK = re.compile(rb"<\?.*?(?:\?>|\Z)|"
                  rb"<(/?)(?:([^\s<>=/\"':!?&]+):)?([^\s<>=/\"':!?&]+)"
                  rb"((?:\s+[^\s<>=/\"'&]+\s*=\s*(?:\"[^\"<]*\"|'[^'<]*'))*)\s*(/?)>", re.S)
WATTR = re.compile(rb"\s+(?:([^\s<>=/\"':&]+):)?([^\s<>=/\"':&]+)\s*=\s*(?:\"([^\"<]*)\"|'([^'<]*)')")
ROOT = re.compile(rb"<(?![?!])(?:([^\s<>/:]+):)?([^\s<>/:]+)")
MAX_ATTRS = 8192            # a tag we read attributes from with more text than this is refused, not half-read


def xml_guard(data, plain_doctype=False):
    """Refuse an XML part that a real XML reader could understand differently from
    the byte scanners below: UTF-16/32 or other encodings, DOCTYPE / entities.
    (plain_doctype: one DOCTYPE line that defines nothing is let through; the Mac's
    own .odt files have one in their manifest.)"""
    if not data.strip():
        return
    if data[:2] in (b"\xff\xfe", b"\xfe\xff") or b"\x00" in data:
        refuse()
    body = data[3:] if data[:3] == b"\xef\xbb\xbf" else data
    start = body.lstrip(b" \t\r\n")
    if start[:1] != b"<":
        refuse()
    if start[:5] == b"<?xml":
        end = start.find(b"?>")
        if end < 0:
            refuse()
        enc = re.search(rb"encoding\s*=\s*[\"']([^\"']*)[\"']", start[:end])
        if enc and enc.group(1).strip().lower() not in (b"utf-8", b"utf8"):
            refuse()
    if b"<!ENTITY" in data:
        refuse()
    if b"<!DOCTYPE" in data and not (plain_doctype and data.count(b"<!DOCTYPE") == 1 and re.search(rb"<!DOCTYPE\s[^<>\[\]]{0,300}>", data)):
        refuse()


def ns_map(data):
    """prefix -> the namespace names it is bound to anywhere in the part (None = no prefix)."""
    out = {}
    for m in XMLNS.finditer(data):
        uri = m.group(2) if m.group(2) is not None else m.group(3)
        if b"&" in uri:
            refuse()                                  # a namespace spelled with character references
        out.setdefault(m.group(1), set()).add(uri)
    return out


def ns_prefixes(ns, uris):
    """Prefixes bound to one of `uris`. Unprefixed, oddly named or re-bound ones are refused."""
    found = set()
    for pre, bound in ns.items():
        if bound & set(uris):
            if pre is None or not NAME_OK.match(pre) or not bound <= set(uris):
                refuse()
            found.add(pre)
    return found


def unent(value):
    """Attribute value with &#48; style references decoded (a style id can be spelled that way)."""
    if b"&" not in value:
        return value
    if b"&" in ENT.sub(b"", value):
        refuse()
    def sub(m):
        e = m.group(1)
        try:
            if e[:2] == b"#x":
                return chr(int(e[2:], 16)).encode("utf-8")
            if e[:1] == b"#":
                return chr(int(e[1:])).encode("utf-8")
        except (ValueError, UnicodeError):
            refuse()
        if e not in ENT_NAMES:
            refuse()
        return ENT_NAMES[e]
    return ENT.sub(sub, value)


def attrs_of(blob, prefixes=None):
    """Attributes of a tag as local name -> value: those in the given namespace
    prefixes, or (prefixes=None) the ones written without a prefix."""
    if len(blob) > MAX_ATTRS:
        refuse()
    out = {}
    for m in WATTR.finditer(blob):
        if (m.group(1) in prefixes) if prefixes is not None else (m.group(1) is None):
            if m.group(2) in out:
                refuse()
            out[m.group(2)] = unent(m.group(3) if m.group(3) is not None else m.group(4))
    return out


def walk(data, wp):
    """Every tag of a Word part: (match, closing, prefix, local name, Word name or None,
    attribute text, self-closing, names of the open parent elements).
    Refuses anything that is not plain, properly nested XML."""
    if b"<!--" in data or b"<![CDATA[" in data:
        refuse()                                      # Word never writes these; they can hide a tag from this scanner
    stack, path, pos = [], [], 0
    for m in WTOK.finditer(data):
        if data.find(b"<", pos, m.start()) != -1:
            refuse()
        pos = m.end()
        if m.group(3) is None:
            tok = m.group(0)
            if not tok.endswith(b"?>") or b"<" in tok[1:]:
                refuse()
            continue
        close, pre, local, blob, selfc = m.groups()
        name = local if pre in wp else None
        if close:
            if selfc or blob or not stack or stack[-1] != (pre, local):
                refuse()
            stack.pop()
            path.pop()
            yield m, True, pre, local, name, blob, False, path
        else:
            yield m, False, pre, local, name, blob, bool(selfc), path
            if not selfc:
                stack.append((pre, local))
                path.append(name)
    if data.find(b"<", pos) != -1 or stack:
        refuse()


# ------------------------------------------------------------- Word: colours
ANY = "any"                 # a colour this scanner can't work out: treated as "could be invisible"
AUTO = "auto"
WHITE = frozenset([(255, 255, 255)])
BLACK = frozenset([(0, 0, 0)])
HIGHLIGHT = {b"black": "000000", b"blue": "0000FF", b"cyan": "00FFFF", b"green": "00FF00", b"magenta": "FF00FF",
             b"red": "FF0000", b"yellow": "FFFF00", b"white": "FFFFFF", b"darkblue": "000080", b"darkcyan": "008080",
             b"darkgreen": "008000", b"darkmagenta": "800080", b"darkred": "800000", b"darkyellow": "808000",
             b"darkgray": "808080", b"lightgray": "C0C0C0"}
TH_KEY = {b"dark1": b"dk1", b"light1": b"lt1", b"dark2": b"dk2", b"light2": b"lt2", b"text1": b"dk1", b"background1": b"lt1",
          b"text2": b"dk2", b"background2": b"lt2", b"hyperlink": b"hlink", b"followedHyperlink": b"folHlink"}
TH_ALIAS = {b"background1": b"bg1", b"text1": b"t1", b"background2": b"bg2", b"text2": b"t2",
            b"hyperlink": b"hyperlink", b"followedHyperlink": b"followedHyperlink"}
TH_DEFAULT = {b"dk1": "000000", b"lt1": "FFFFFF", b"dk2": "44546A", b"lt2": "E7E6E6", b"accent1": "4472C4", b"accent2": "ED7D31",
              b"accent3": "A5A5A5", b"accent4": "FFC000", b"accent5": "5B9BD5", b"accent6": "70AD47", b"hlink": "0563C1", b"folHlink": "954F72"}
for _i in b"123456":
    TH_KEY[b"accent" + bytes([_i])] = b"accent" + bytes([_i])
    TH_ALIAS[b"accent" + bytes([_i])] = b"accent" + bytes([_i])


def hex_rgb(v):
    v = v if isinstance(v, str) else v.decode("ascii", "replace")
    return (int(v[0:2], 16), int(v[2:4], 16), int(v[4:6], 16))


def close_to(a, b):
    """Two colours a person can't tell apart (same test as the reader's own colour check)."""
    return abs(a[0] - b[0]) + abs(a[1] - b[1]) + abs(a[2] - b[2]) < 31


def read_theme(parts):
    """The colour scheme(s) of the document: scheme name -> possible colours, plus any
    clrSchemeMapping. With several candidates every one is kept (the worst case counts)."""
    colours, maps, seen = {}, [], False
    names = rb"dk1|lt1|dk2|lt2|accent[1-6]|hlink|folHlink"
    for data in parts:
        if b"clrSchemeMapping" in data:
            for m in re.finditer(rb"<[^\s<>/:]+:clrSchemeMapping((?:\s[^<>]{0,2000})?)/?>", data):
                maps.append(dict((a.group(2), a.group(3) if a.group(3) is not None else a.group(4)) for a in WATTR.finditer(m.group(1))))
        if b"clrScheme" not in data:
            continue
        for m in re.finditer(rb"<([^\s<>/:]+):(" + names + rb")\s*>(.{0,4000}?)</\1:\2\s*>", data, re.S):
            seen = True
            got = colours.setdefault(m.group(2), set())
            found = False
            for c in re.finditer(rb"<[^\s<>/:]+:([A-Za-z]+)((?:\s[^<>]*)?)/?>", m.group(3)):
                found = True
                at = dict((a.group(2), a.group(3) if a.group(3) is not None else a.group(4)) for a in WATTR.finditer(c.group(2)))
                val = at.get(b"lastClr") if c.group(1) == b"sysClr" else at.get(b"val") if c.group(1) == b"srgbClr" else None
                if val is None and c.group(1) == b"sysClr":
                    val = {b"window": b"FFFFFF", b"windowText": b"000000"}.get(at.get(b"val"))
                if val is not None and re.match(rb"[0-9A-Fa-f]{6}\Z", val):
                    got.add(hex_rgb(val))
                else:
                    got.add(ANY)
            if not found:
                got.add(ANY)
    if not seen:
        colours = dict((k, set([hex_rgb(v)])) for k, v in TH_DEFAULT.items())      # no theme part: Word's built-in one
    return {"colours": colours, "maps": maps}


def theme_colour(name, tint, shade, theme):
    name = name.strip()
    keys = set()
    if name in TH_KEY:
        keys.add(TH_KEY[name])
    for mp in theme["maps"]:
        k = TH_KEY.get((mp.get(TH_ALIAS.get(name)) or b"").strip())
        if k:
            keys.add(k)
    if not keys:
        return ANY
    out = set()
    for k in keys:
        got = theme["colours"].get(k)
        if not got or ANY in got:
            return ANY
        out |= got
    try:
        t = int(tint, 16) / 255.0 if tint is not None else None
        s = int(shade, 16) / 255.0 if shade is not None else None
    except ValueError:
        return ANY
    if t is not None:
        out = set(tuple(int(round(c * t + 255 * (1 - t))) for c in rgb) for rgb in out)
    if s is not None:
        out = set(tuple(int(round(c * s)) for c in rgb) for rgb in out)
    return frozenset(out)


def colour_of(at, theme, val=b"val", th=b"themeColor", tint=b"themeTint", shade=b"themeShade"):
    """A w:color / w:shd colour: AUTO, a set of possible colours, or ANY."""
    tc = at.get(th)
    if tc is not None and tc.strip() not in (b"", b"none"):
        return theme_colour(tc, at.get(tint), at.get(shade), theme)
    v = (at.get(val) or b"auto").strip()
    if v.lower() == b"auto":
        return AUTO
    if not re.match(rb"[0-9A-Fa-f]{6}\Z", v):
        refuse()
    return frozenset([hex_rgb(v)])


def shade_of(at, theme):
    """What is behind text with this w:shd: a set of possible colours, ANY, or False (nothing)."""
    fill = colour_of(at, theme, b"fill", b"themeFill", b"themeFillTint", b"themeFillShade")
    ink = colour_of(at, theme, b"color")
    pat = (at.get(b"val") or b"clear").strip().lower()
    if pat in (b"clear", b"nil"):
        return False if fill == AUTO else fill
    if ANY in (fill, ink):
        return ANY
    fill = WHITE if fill == AUTO else fill
    ink = BLACK if ink == AUTO else ink
    if pat == b"solid":
        return ink
    m = re.match(rb"pct(\d{1,3})\Z", pat)
    if m:
        k = min(int(m.group(1)), 100) / 100.0
        return frozenset(tuple(int(round(i[n] * k + f[n] * (1 - k))) for n in range(3)) for i in ink for f in fill)
    return frozenset(fill | ink)                      # stripes and such: either colour could be behind a letter


def half_points(v):
    m = re.match(rb"\s*(\d{1,7}(?:\.\d{1,7})?)\s*(pt|mm|cm|in|pc|pi)?\s*\Z", v or b"")
    if not m:
        refuse()
    n = float(m.group(1))
    return n if m.group(2) is None else 2 * n * {b"pt": 1, b"mm": 72 / 25.4, b"cm": 72 / 2.54, b"in": 72, b"pc": 12, b"pi": 12}[m.group(2)]


def is_on(at):
    v = at.get(b"val")
    return v is None or v.strip().lower() not in (b"0", b"false", b"off")


def rpr_prop(name, blob, wp, props, theme):
    """Record one run-property element that can make text invisible."""
    if name in HIDE:
        props["vanish"] = bool(is_on(attrs_of(blob, wp)) or props.get("vanish"))    # vanish, specVanish, webHidden: any one hides
        return
    key = {b"color": "color", b"sz": "sz", b"shd": "bg", b"highlight": "hl", b"w": "w"}.get(name)
    if key is None:
        return
    if key in props:
        refuse()                                      # the same property twice: which one Word uses is anyone's guess
    at = attrs_of(blob, wp)
    if key == "color":
        props[key] = colour_of(at, theme)
    elif key == "sz":
        props[key] = half_points(at.get(b"val"))
    elif key == "bg":
        props[key] = shade_of(at, theme)
    elif key == "hl":
        v = (at.get(b"val") or b"none").strip().lower()
        if v == b"none":
            props[key] = False
        elif v in HIGHLIGHT:
            props[key] = frozenset([hex_rgb(HIGHLIGHT[v])])
        else:
            refuse()
    else:
        m = re.match(rb"\s*(\d{1,6})\s*%?\s*\Z", at.get(b"val") or b"100")
        if not m:
            refuse()
        props[key] = int(m.group(1))


# -------------------------------------------------------------- Word: styles
def style_table(data, wp, theme):
    """One styles part: style id -> the hiding properties it gives (following basedOn),
    the document defaults, and which styles apply when none is named."""
    own, parent, defaults, base, cur = {}, {}, {}, {}, None
    for m, close, pre, local, name, blob, selfc, path in walk(data, wp):
        if close:
            if name == b"style" and path and path[-1] == b"styles":
                cur = None
            continue
        if name is None or not path:
            continue
        up = path[-1]
        if name == b"style" and up == b"styles":
            at = attrs_of(blob, wp)
            sid, cur = at.get(b"styleId"), None
            if sid is None:
                continue
            if sid in own:
                refuse()                              # two styles with one id
            own[sid] = {}
            kind = (at.get(b"type") or b"paragraph").strip().lower()
            if (at.get(b"default") or b"").strip().lower() in (b"1", b"true", b"on"):
                if kind in defaults:
                    refuse()                          # two default styles of one kind
                defaults[kind] = sid
            if not selfc:
                cur = sid
        elif cur is not None:
            if name == b"basedOn" and up == b"style":
                parent[cur] = attrs_of(blob, wp).get(b"val")
            elif up == b"rPr" and len(path) > 1:
                if path[-2] == b"style":
                    rpr_prop(name, blob, wp, own[cur], theme)
                elif name in HIDE and is_on(attrs_of(blob, wp)):
                    own[cur]["vanish"] = True         # hidden for part of a table (first row...): the whole style counts
            elif name == b"shd" and len(path) > 1 and path[-2] == b"style" and up in (b"pPr", b"tcPr"):
                own[cur]["pbg" if up == b"pPr" else "cbg"] = shade_of(attrs_of(blob, wp), theme)
        elif up == b"rPr" and len(path) > 2 and path[-2] == b"rPrDefault" and path[-3] == b"docDefaults":
            rpr_prop(name, blob, wp, base, theme)     # <w:docDefaults>: what every run starts with
    styles = {}
    for sid in own:
        merged, seen, s = {}, set(), sid
        while s is not None and s not in seen:
            seen.add(s)
            for k, v in own.get(s, {}).items():
                merged.setdefault(k, v)
            s = parent.get(s)
        styles[sid] = merged
    return {"styles": styles, "base": base, "para": styles.get(defaults.get(b"paragraph"), {}),
            "char": styles.get(defaults.get(b"character"), {}), "table": styles.get(defaults.get(b"table"), {})}


NO_STYLES = {"styles": {}, "base": {}, "para": {}, "char": {}, "table": {}}


def run_hidden(run, table):
    """Would a person not see this run's text, with the styles of one styles part?"""
    st = table["styles"]
    para = run["para"]
    pstyle = st.get(para["style"]) if para is not None and para["style"] is not None else None
    if pstyle is None:
        pstyle = table["para"]                        # no style named, or an unknown one: the default paragraph style
    tstyles = [st.get(t["style"]) if t["style"] in st else table["table"] for t in reversed(run["tbls"])]
    chain = [run["own"], st.get(run["rstyle"]) or {}, pstyle] + tstyles + [table["char"], table["base"]]
    def first(key, links=chain):
        for c in links:
            if key in c:
                return c[key]
        return None
    # Hidden: what the run says itself wins; otherwise any style level or the defaults saying "hidden" hides it.
    vanish = run["own"].get("vanish")
    if vanish or (vanish is None and any(c.get("vanish") for c in chain[1:])):
        return True
    sz, scale = first("sz"), first("w")
    if (sz is not None and sz <= 6) or (scale is not None and scale < 20):
        return True                                   # 3 pt or smaller, or squeezed to under a fifth of its width
    colour = first("color")
    if colour is None or colour == AUTO:
        return False                                  # automatic colour always contrasts with what is behind it
    if colour == ANY:
        return True
    behind = first("hl") or first("bg")
    if not behind and para is not None and para["bg"] is not None:
        behind = para["bg"]
    if not behind:
        behind = first("pbg", [pstyle])
    if not behind and run["cell"] is not None:
        behind = run["cell"]["bg"]
    if not behind:
        behind = first("cbg", tstyles)
    if behind == ANY:
        return True
    return any(close_to(c, b) for c in colour for b in (behind or WHITE))


def clean_part(data, tables, theme, must=False):
    ns = ns_map(data)
    wp = ns_prefixes(ns, MAIN)
    if not wp:
        if must:
            refuse()                                  # the document body with no Word markup this scanner can see
        return data, 0
    mcp = ns_prefixes(ns, (MC,))
    ignored = set()                                   # prefixes Word is told to skip and does not understand
    for p in mcp:
        for m in re.finditer(re.escape(p) + rb":Ignorable\s*=\s*(?:\"([^\"]*)\"|'([^']*)')", data):
            for q in unent(m.group(1) if m.group(1) is not None else m.group(2)).split():
                if not (ns.get(q) and ns[q] <= KNOWN):
                    ignored.add(q)
    cuts, hidden = [], 0
    paras, tbls, cells, runs, alts, drops, t_at = [], [], [], [], [], [], None
    for m, close, pre, local, name, blob, selfc, path in walk(data, wp):
        depth = len(path)
        if close:
            if drops and drops[-1]["depth"] == depth:
                d = drops.pop()
                if d["count"] and d["had"]:
                    hidden += 1
            if pre in mcp and local == b"AlternateContent" and alts and alts[-1]["depth"] == depth:
                alts.pop()
            if name == b"p" and paras:
                paras.pop()
            elif name == b"tbl" and tbls:
                tbls.pop()
            elif name == b"tc" and cells:
                cells.pop()
            elif name == b"r" and runs:
                r = runs.pop()
                spans = r["spans"] + r["inner"]
                if spans and any(run_hidden(r, t) for t in tables):
                    if any(b > a for a, b in spans):
                        hidden += 1
                    cuts.extend(spans)
                elif runs:
                    runs[-1]["inner"].extend(spans)   # a text box inside a run: hidden with the run that holds it
            elif name in TEXT and t_at is not None:
                span, t_at = (t_at, m.start()), None
                if drops:
                    cuts.append(span)
                    if span[1] > span[0]:
                        drops[-1]["had"] = True
                elif runs:
                    runs[-1]["spans"].append(span)
            continue
        if name is None:
            if selfc:
                continue
            if pre in mcp and local == b"AlternateContent":
                alts.append({"depth": depth, "taken": False})
            elif pre in mcp and alts and alts[-1]["depth"] == depth - 1 and local in (b"Choice", b"Fallback"):
                # Word shows the first Choice whose needs it understands, else the Fallback. The other
                # branches are a second copy (or text only an attacker's reader would see): cut them.
                if local == b"Choice":
                    needs = (attrs_of(blob).get(b"Requires") or b"").split()
                    ok = bool(needs) and all(ns.get(q) and ns[q] <= KNOWN for q in needs)
                    if ok and not alts[-1]["taken"]:
                        alts[-1]["taken"] = True
                    else:
                        drops.append({"depth": depth, "count": True, "had": False})
                elif alts[-1]["taken"]:
                    drops.append({"depth": depth, "count": False, "had": False})
            elif pre in ignored:
                drops.append({"depth": depth, "count": True, "had": False})
            continue
        up = path[-1] if path else None
        up2 = path[-2] if depth > 1 else None
        if name == b"p":
            if not selfc:
                paras.append({"style": None, "bg": None})
        elif name == b"tbl":
            if not selfc:
                tbls.append({"style": None})
        elif name == b"tc":
            if not selfc:
                cells.append({"bg": None})
        elif name == b"r":
            if not selfc:
                runs.append({"own": {}, "rstyle": None, "spans": [], "inner": [], "para": paras[-1] if paras else None,
                             "tbls": list(tbls), "cell": cells[-1] if cells else None})
        elif name in TEXT:
            if not selfc:
                t_at = m.end()
        elif up == b"rPr" and up2 == b"r" and runs:   # the run's own formatting (not a tracked change's old one)
            if name == b"rStyle":
                runs[-1]["rstyle"] = attrs_of(blob, wp).get(b"val")
            else:
                rpr_prop(name, blob, wp, runs[-1]["own"], theme)
        elif up == b"pPr" and up2 == b"p" and paras:
            if name == b"pStyle":
                paras[-1]["style"] = attrs_of(blob, wp).get(b"val")
            elif name == b"shd":
                paras[-1]["bg"] = shade_of(attrs_of(blob, wp), theme)
        elif name == b"tblStyle" and up == b"tblPr" and up2 == b"tbl" and tbls:
            tbls[-1]["style"] = attrs_of(blob, wp).get(b"val")
        elif name == b"shd" and up == b"tcPr" and up2 == b"tc" and cells:
            cells[-1]["bg"] = shade_of(attrs_of(blob, wp), theme)
    if not cuts:
        return data, hidden
    cuts.sort()
    out, pos = [], 0
    for a, b in cuts:
        if a >= pos:
            out.append(data[pos:a])
            pos = b
    out.append(data[pos:])
    return b"".join(out), hidden


# ------------------------------------------------------------------------ RTF
RTF_TOKEN = re.compile(rb"\\([A-Za-z]+)(-?\d+)? ?|\\'[0-9A-Fa-f]{2}|\\[^A-Za-z]|[{}]|[^\\{}]+", re.S)


def rtf_tokens(data):
    """(token, control word, number) through the file. \\binN and the N raw bytes after it
    are left out: Word skips those bytes, so they must never be read as text or commands."""
    pos, n = 0, len(data)
    while pos < n:
        m = RTF_TOKEN.match(data, pos)
        if not m:
            yield data[pos:], None, None              # a lone backslash at the very end
            return
        pos = m.end()
        word, num = m.group(1), m.group(2)
        if word == b"bin" and num and num[:1] != b"-":
            pos += n if len(num) > 12 else int(num)
            continue
        yield m.group(0), word, num


def rtf_tables(data):
    """Style numbers whose stylesheet entry says hidden (\\v), following \\sbasedon,
    and the colour table (None = the automatic colour)."""
    own, parent, depth, sheet, cur = {}, {}, 0, None, None
    ctab, colours, rgb, tabs = None, [], [None, None, None], 0
    for tok, word, num in rtf_tokens(data):
        if tok == b"{":
            depth += 1
            if sheet is not None and depth == sheet + 1:
                cur = None
        elif tok == b"}":
            if sheet is not None and depth == sheet:
                sheet = -1                              # end of the stylesheet
            if ctab is not None and depth == ctab:
                ctab = None
            depth -= 1
        elif word:
            if word == b"stylesheet" and sheet is None:
                sheet = depth
            elif word == b"colortbl":
                tabs += 1
                if tabs > 1:
                    refuse()                            # two colour tables: can't tell which one counts
                ctab = depth
            elif ctab is not None and word in (b"red", b"green", b"blue"):
                rgb[(b"red", b"green", b"blue").index(word)] = min(int(num or 0), 255) if (num or b"0")[:1] != b"-" and len(num or b"") < 6 else 0
            elif sheet is not None and sheet >= 0 and depth == sheet + 1:
                if word in (b"s", b"cs", b"ds", b"ts") and cur is None:
                    cur = (word, int(num or 0))
                elif word == b"v" and cur is not None:
                    own[cur] = num != b"0"
                elif word == b"sbasedon" and cur is not None:
                    parent[cur] = int(num or 0)
        elif ctab is not None and tok[:1] != b"\\":
            for _ in range(tok.count(b";")):
                colours.append(None if rgb == [None, None, None] else tuple(c or 0 for c in rgb))
                rgb = [None, None, None]
                if len(colours) > 100000:
                    refuse()
    out = set()
    for key in set(own) | set(parent):
        seen, k = set(), key
        while k is not None and k not in seen:
            seen.add(k)
            if k in own:
                if own[k]:
                    out.add(key)
                break
            p = parent.get(k)
            k = (k[0], p) if p is not None else None
    return out, colours


RTF_CHAR = {"v": None, "wh": False, "cs": False, "cf": 0, "hl": 0, "cb": 0, "shd": 0, "cfp": 0, "scale": 100, "fs": 24, "exp": 0}
RTF_PARA = {"ps": False, "pcb": 0, "pshd": 0, "pcf": 0}
RTF_NUM = {b"cf": "cf", b"highlight": "hl", b"cb": "cb", b"chcbpat": "cb", b"chshdng": "shd", b"chcfpat": "cfp", b"charscalex": "scale",
           b"fs": "fs", b"expndtw": "exp", b"cbpat": "pcb", b"shading": "pshd", b"cfpat": "pcf"}


def rtf_hid(s, colours):
    """Is text written in this state something a person would not see?"""
    if s["v"] is None and (s["cs"] or s["ps"]):
        return True
    if s["v"] or s["wh"] or s["scale"] < 20 or s["fs"] <= 6 or s["exp"] <= -100:
        return True                                   # hidden, squeezed, 3 pt or smaller, or letters pushed onto each other
    def col(i):
        return colours[i] if 0 < i < len(colours) else None
    fg = col(s["cf"])
    if fg is None:
        return False                                  # automatic colour
    behind = [col(s["hl"])]
    if behind[0] is None:
        behind = [col(s["cb"])] + ([col(s["cfp"]) or (0, 0, 0)] if s["shd"] > 0 else [])
    if not any(b is not None for b in behind):
        behind = [col(s["pcb"])] + ([col(s["pcf"]) or (0, 0, 0)] if s["pshd"] > 0 else [])
    return any(b is not None and close_to(fg, b) for b in behind)


def clean_rtf(data):
    """Drop text a person would not see: hidden (\\v ... \\v0, or a style the stylesheet marks
    hidden), the same colour as its background, squeezed or tiny, and the ANSI copy in \\upr."""
    hidden_styles, colours = rtf_tables(data)
    out, stack, runs, was = [], [], 0, False
    s = dict(RTF_CHAR, **RTF_PARA)
    s["upr"] = False
    hid = False
    it = rtf_tokens(data)
    ud = 0
    for tok, word, num in it:
        if ud:
            # The group after the dropped one is {\*\ud{...}}: take the "\*\ud" off so a reader that
            # doesn't know \ud still shows it (it is the branch Word shows).
            if ud == 1 and tok == b"{":
                ud = 2
            elif ud == 2 and tok == b"\\*":
                ud = 3
                continue
            elif ud == 3 and word == b"ud":
                ud = 0
                continue
            else:
                ud = 0
        if tok == b"{":
            if s["upr"]:
                # {\upr{ANSI copy}{\*\ud{what Word shows}}}: leave the first group out.
                s["upr"], depth = False, 1
                for t2, _w, _n in it:
                    depth += 1 if t2 == b"{" else -1 if t2 == b"}" else 0
                    if depth == 0:
                        break
                out.append(b"{}")
                ud = 1
                continue
            stack.append(dict(s))
            out.append(tok)
        elif tok == b"}":
            s = stack.pop() if stack else dict(RTF_CHAR, upr=False, **RTF_PARA)
            hid = rtf_hid(s, colours)
            out.append(tok)
        elif word:
            if word in RTF_NUM:
                key = RTF_NUM[word]
                s[key] = int(num) if num and len(num) < 12 else RTF_CHAR.get(key, 0) if not num else 0
            elif word == b"v":
                s["v"] = num != b"0"
            elif word == b"webhidden":
                s["wh"] = num != b"0"
            elif word == b"plain":
                s.update(RTF_CHAR)
            elif word == b"pard":
                s.update(RTF_PARA)
            elif word == b"cs":
                s["cs"] = (b"cs", int(num or 0)) in hidden_styles
            elif word == b"s":
                s["ps"] = (b"s", int(num or 0)) in hidden_styles
            elif word == b"upr":
                s["upr"] = True
            elif hid and word in (b"u", b"tab", b"emdash", b"endash", b"bullet", b"lquote", b"rquote", b"ldblquote", b"rdblquote",
                                  b"emspace", b"enspace", b"qmspace", b"zwj", b"zwnj"):
                continue                                # characters written as control words
            hid = rtf_hid(s, colours)
            out.append(tok)
        elif hid:
            if not was and tok.strip():
                runs += 1
            if tok in (b"\\\n", b"\\\r") or (tok[:1] != b"\\" and b"\n" in tok and not tok.strip()):
                out.append(tok)                         # keep line structure
            was = True
            continue
        else:
            out.append(tok)
        was = False if not hid else was
    return b"".join(out), runs


# --------------------------------------------------------------- OpenDocument
ODF_TEXT = b"urn:oasis:names:tc:opendocument:xmlns:text:1.0"
ODF_STYLE = b"urn:oasis:names:tc:opendocument:xmlns:style:1.0"
XTOK = re.compile(rb"<!--.*?(?:-->|\Z)|<!\[CDATA\[.*?(?:\]\]>|\Z)|<\?.*?(?:\?>|\Z)|"   # unclosed: runs to the end once
                  rb"<(/?)([A-Za-z_][\w.\-]*:)?([A-Za-z_][\w.\-]*)((?:\s+[\w.\-:]+\s*=\s*(?:\"[^\"]*\"|'[^']*'))*)\s*(/?)>", re.S)
XATTR = re.compile(rb"([\w.\-]+:)?([\w.\-]+)\s*=\s*(?:\"([^\"]*)\"|'([^']*)')")


def odf_prefixes(data, uri):
    return set(p + b":" for p in ns_prefixes(ns_map(data), (uri,)))


def xattrs(blob):
    return dict(((m.group(1) or b"") + m.group(2), unent(m.group(3) if m.group(3) is not None else m.group(4))) for m in XATTR.finditer(blob or b""))


def local_attrs(blob):
    """Attributes by their name without the prefix (text:display -> display)."""
    return dict((m.group(2), unent(m.group(3) if m.group(3) is not None else m.group(4))) for m in XATTR.finditer(blob or b""))


def odf_points(v):
    m = re.match(rb"\s*(\d+(?:\.\d+)?)\s*(pt|in|cm|mm|px|pc)\s*\Z", v or b"")
    if not m or len(m.group(1)) > 12:
        return None
    return float(m.group(1)) * {b"pt": 1, b"in": 72, b"cm": 72 / 2.54, b"mm": 72 / 25.4, b"px": 0.75, b"pc": 12}[m.group(2)]


def odf_text_hidden(at):
    """Do these text properties make the text something a person would not see?"""
    if b"display" in at and at[b"display"].strip().lower() != b"true":
        return True                                   # text:display none / condition
    scale = re.match(rb"\s*(\d+(?:\.\d+)?)\s*%\s*\Z", at.get(b"text-scale") or b"")
    if scale and float(scale.group(1)[:12]) < 20:
        return True
    size = odf_points(at.get(b"font-size"))
    if size is not None and size <= 3:
        return True
    fg, bg = at.get(b"color"), at.get(b"background-color")
    hexc = re.compile(rb"\s*#([0-9A-Fa-f]{6})\s*\Z")
    if fg and bg and hexc.match(fg) and hexc.match(bg):
        return close_to(hex_rgb(hexc.match(fg).group(1)), hex_rgb(hexc.match(bg).group(1)))
    return False


def odf_styles(parts):
    """Names of styles whose text is not shown (text:display none/condition, tiny, squeezed,
    or the same colour as its own background), following parents."""
    own, parent, other = {}, {}, set()
    for data in parts:
        sp, cur, default = odf_prefixes(data, ODF_STYLE), None, False
        for m in XTOK.finditer(data):
            if m.group(3) is None:
                continue
            close, pre, name, blob, selfc = m.groups()
            if pre not in sp:
                continue
            if name in (b"style", b"default-style"):
                if close:
                    cur, default = None, False
                else:
                    at = xattrs(blob)
                    cur = next((at[k + b"name"] for k in sp if k + b"name" in at), None)
                    par = next((at[k + b"parent-style-name"] for k in sp if k + b"parent-style-name" in at), None)
                    default = name == b"default-style" and not selfc
                    if cur is not None and par is not None:
                        parent[cur] = par
                    if selfc:
                        cur = None
            elif name == b"text-properties" and not close:
                at = local_attrs(blob)
                hid = odf_text_hidden(at)
                if default and hid:
                    refuse()                          # the document's default text is invisible
                if cur is not None:
                    if b"display" in at:
                        own[cur] = at[b"display"].strip().lower() != b"true" or own.get(cur, False)   # defined twice: "hidden" wins
                    elif hid:
                        other.add(cur)                # tiny, squeezed or background-coloured: a child style can't undo it here
    out = {}
    for sid in set(own) | set(parent) | other:
        seen, cur = set(), sid
        while cur is not None and cur not in seen:
            seen.add(cur)
            if cur in other:
                out[sid] = True
                break
            if cur in own and sid not in out:
                out[sid] = own[cur]
                if own[cur]:
                    break
            cur = parent.get(cur)
    return set(k for k, v in out.items() if v)


def odf_hidden_paragraphs(data, tp):
    """Where the paragraphs start that hold a LibreOffice "hidden paragraph" field."""
    found, stack = set(), []
    for m in XTOK.finditer(data):
        if m.group(3) is None:
            continue
        close, pre, name, blob, selfc = m.groups()
        if close:
            if stack:
                stack.pop()
            continue
        if pre in tp and name == b"hidden-paragraph":
            for at in reversed(stack):
                if at is not None:
                    found.add(at)
                    break
        if not selfc:
            stack.append(m.start() if pre in tp and name in (b"p", b"h") else None)
    return found


def clean_odf(data, hidden_styles, must=False):
    """Cut the text of everything that is not shown: spans/paragraphs/cells in a hidden
    style, sections marked text:display none (or shown only on a condition), and
    LibreOffice's hidden-text, conditional-text and hidden-paragraph fields."""
    tp = odf_prefixes(data, ODF_TEXT)
    if not tp:
        if must:
            refuse()                                  # the document body with no text markup this scanner can see
        return data, 0
    hidden_paras = odf_hidden_paragraphs(data, tp)
    out, stack, pos, runs = [], [], 0, 0
    for m in XTOK.finditer(data):
        gap = data[pos:m.start()]
        if b"<" in gap:
            refuse()                                  # a tag this scanner could not read
        hid = bool(stack and stack[-1][1])
        if m.group(3) is None:                         # comment, CDATA or processing instruction
            if hid:
                if gap.strip() or m.group(0).startswith(b"<![CDATA["):
                    runs += 1
            else:
                out.append(gap)
                tok = m.group(0)
                if tok.endswith((b"-->", b"]]>", b"?>")):
                    out.append(tok)
                else:
                    runs += 1                          # never closed: the rest of the file is dropped, not passed on unchecked
            pos = m.end()
            continue
        if hid:
            if gap.strip():
                runs += 1
        else:
            out.append(gap)
        out.append(m.group(0))                         # markup stays, so the file is still well formed
        pos = m.end()
        close, pre, name, blob, selfc = m.groups()
        if close:
            if not stack or stack[-1][0] != (pre, name):
                refuse()                              # tags that don't pair up
            stack.pop()
            continue
        at = local_attrs(blob)
        mine = m.start() in hidden_paras
        if pre in tp:
            if name in (b"hidden-text", b"conditional-text"):
                mine = True
            disp = at.get(b"display")
            if disp is not None and disp.strip().lower() != b"true":
                mine = True
        for key, value in at.items():
            if key.endswith(b"style-name") and value in hidden_styles:
                if key == b"default-cell-style-name" and selfc:
                    refuse()                          # a whole table column in a hidden style
                mine = True
        if not selfc:
            stack.append(((pre, name), hid or mine))
    tail = data[pos:]
    if b"<" in tail:
        refuse()
    if stack and stack[-1][1]:                          # file ends inside a hidden part: drop the rest
        if tail.strip():
            runs += 1
    else:
        out.append(tail)
    return b"".join(out), runs


# ----------------------------------------------------------------- the files
def open_zip(src):
    zin = zipfile.ZipFile(src)
    infos = zin.infolist()
    if len(infos) > 5000 or sum(i.file_size for i in infos) > 400 << 20:
        raise SystemExit(4)
    names = [i.filename.lower() for i in infos if not i.is_dir()]
    if len(set(names)) != len(names):
        refuse()                                      # two parts with one name: readers disagree on which one counts
    return zin, infos


def looks_xml(name, data):
    """An XML part by its name, or Word markup stored under some other name (in any encoding)."""
    if name.lower().endswith((".xml", ".rels")):
        return True
    return any(mark in data for mark in (b"wordprocessingml", b"w\x00o\x00r\x00d\x00p\x00r\x00o\x00c\x00e\x00s\x00s\x00i\x00n\x00g\x00m\x00l"))


def main_odt(src, dst):
    zin, infos = open_zip(src)
    parts = {}
    for name in ("content.xml", "styles.xml"):
        try:
            parts[name] = zin.read(name)
        except KeyError:
            continue
        xml_guard(parts[name])
    if "content.xml" not in parts:
        refuse()
    hidden_styles = odf_styles(parts.values())
    total = 0
    with zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED) as zout:
        for info in infos:
            if info.is_dir() or info.filename.startswith("/") or ".." in info.filename.split("/"):
                continue
            data = parts.get(info.filename)
            if data is None:
                data = zin.read(info.filename)
                if info.filename.lower().endswith(".xml"):
                    # no entity or encoding tricks in any part, not only the two read above
                    xml_guard(data, plain_doctype=info.filename == "META-INF/manifest.xml")
                    ns_map(data)
            else:
                data, n = clean_odf(data, hidden_styles, must=info.filename == "content.xml")
                total += n
            zout.writestr(info.filename, data, zipfile.ZIP_STORED if info.filename == "mimetype" else zipfile.ZIP_DEFLATED)
    sys.stdout.write(json.dumps({"hidden": total}))


WORD_ROOTS = (b"document", b"hdr", b"ftr", b"footnotes", b"endnotes", b"comments", b"styles", b"glossaryDocument")


def main_docx(src, dst):
    zin, infos = open_zip(src)
    # Word finds its parts through relationship files, so a part can sit anywhere in the
    # zip under any name (word/sub/document.xml, other/x.bin). Check every XML part, wherever it is.
    files = [i for i in infos if not (i.is_dir() or i.filename.startswith("/") or ".." in i.filename.split("/"))]
    xml, style_parts, theme_parts, must = set(), [], [], set()
    for info in files:
        data = zin.read(info)
        if not looks_xml(info.filename, data):
            continue
        xml_guard(data)
        xml.add(info.filename)
        wp = ns_prefixes(ns_map(data), MAIN)
        root = ROOT.search(data)
        if root and root.group(2) == b"styles" and root.group(1) in wp:
            style_parts.append((data, wp))
        if info.filename.lower() == "word/document.xml" or (root and root.group(1) and root.group(2) in WORD_ROOTS):
            must.add(info.filename)
        if b"clrScheme" in data:
            theme_parts.append(data)
    if len(style_parts) > 8:
        refuse()
    theme = read_theme(theme_parts)
    # Several styles parts (or a decoy one): a run is cut if any of them would hide it.
    tables = [style_table(data, wp, theme) for data, wp in style_parts] or [NO_STYLES]
    total = 0
    with zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED) as zout:
        for info in files:
            data = zin.read(info)
            if info.filename in xml:                  # style parts too: no runs there, so nothing is cut
                data, n = clean_part(data, tables, theme, must=info.filename in must)
                total += n
            zout.writestr(info.filename, data)
    sys.stdout.write(json.dumps({"hidden": total}))


def main():
    src, dst = sys.argv[1], sys.argv[2]
    if src.lower().endswith(".odt"):
        return main_odt(src, dst)
    if src.lower().endswith(".rtf"):
        with open(src, "rb") as fh:
            data = fh.read((64 << 20) + 1)
        if len(data) > 64 << 20:
            raise SystemExit(4)                       # too big to check fully: refuse rather than cut it off silently
        data, n = clean_rtf(data)
        with open(dst, "wb") as fh:
            fh.write(data)
        sys.stdout.write(json.dumps({"hidden": n}))
        return
    main_docx(src, dst)


main()
