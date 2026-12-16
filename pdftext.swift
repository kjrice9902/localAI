// Local AI - PDF text reader. Created by Claude (Anthropic).
//
// Reads ONLY what a person can actually see on each page:
//  * Every page is rendered to an image and read with Apple's on-device text
//    recognition (Vision). That reads scanned pages, and it is the reference
//    for what is visible.
//  * The PDF's own text layer is used line by line, and only where the
//    recognizer saw text in the same spot on the rendered page. A line of the
//    text layer that sits where nothing is visible (white-on-white, tiny,
//    off-page or covered text: the usual way to hide instructions for an AI)
//    is dropped, however short it is. A line where text is visible but most
//    of its words don't match what was seen is dropped too.
//  * Nothing in the PDF is executed: no JavaScript, links, forms, embedded
//    files or launch actions. The server also runs this in a sandbox with no
//    network and no file writes.
//
// Prints one JSON object: {"pages", "read", "ocr", "hidden", "hidden_lines", "unchecked", "unread", "text"}.
// Exit codes: 0 ok, 2 unreadable, 3 password-protected.
//
// `pdftext --rich <file>` reads Word, RTF, OpenDocument and HTML files the
// same careful way: text that's invisible (white or transparent, tiny, or
// the same color as its background) is dropped. A web page is rewritten
// first (see "HTML pre-pass") so its own markup can't switch the checks off;
// one that can't be checked is refused. Prints {"hidden_runs", "text"}.
// Built by build.sh into the app's Contents/MacOS/pdftext.
import Foundation
import PDFKit
import Vision
import AppKit

let maxPages = 1000                // pages past this are not read
let renderLongSide: CGFloat = 2600 // pixels for the careful text recognition pass
let maxChars = 2_000_000           // stop collecting text past this (the app keeps 2M)

func emit(_ obj: [String: Any]) -> Never {
    guard let data = try? JSONSerialization.data(withJSONObject: obj) else { exit(2) }
    // A full disk, a closed pipe or the server's output cap must end in a clean
    // failure code, not a crash: ignore the signals and check the write.
    signal(SIGPIPE, SIG_IGN)
    signal(SIGXFSZ, SIG_IGN)
    do { try FileHandle.standardOutput.write(contentsOf: data) } catch { exit(4) }
    exit(0)
}

func words(_ s: String, min: Int = 2) -> [String] {
    s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= min }
}

struct Seen { let text: String; let rect: CGRect }   // one recognized line, in page coordinates

func recognize(_ page: PDFPage, accurate: Bool) -> [Seen]? {
    let box = page.bounds(for: .cropBox)           // the area a PDF viewer actually shows
    guard box.width > 1, box.height > 1, box.width.isFinite, box.height.isFinite else { return nil }
    let rot = ((page.rotation % 360) + 360) % 360  // 0, 90, 180 or 270: how the page is displayed
    let sideways = rot == 90 || rot == 270
    let scale = (accurate ? renderLongSide : 1400) / max(box.width, box.height)
    // The rendered image has the page's display orientation, so a sideways page swaps width and height.
    let size = sideways ? NSSize(width: box.height * scale, height: box.width * scale)
                        : NSSize(width: box.width * scale, height: box.height * scale)
    let thumb = page.thumbnail(of: size, for: .cropBox)       // applies page rotation
    guard let cg = thumb.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = accurate ? .accurate : .fast
    req.usesLanguageCorrection = accurate
    if #available(macOS 13.0, *) { req.automaticallyDetectsLanguage = true }
    do { try VNImageRequestHandler(cgImage: cg, options: [:]).perform([req]) } catch { return nil }
    let obs = (req.results ?? []).sorted {
        // top-to-bottom, then left-to-right (Vision's origin is bottom-left)
        abs($0.boundingBox.midY - $1.boundingBox.midY) > 0.01
            ? $0.boundingBox.midY > $1.boundingBox.midY
            : $0.boundingBox.minX < $1.boundingBox.minX
    }
    return obs.compactMap { o -> Seen? in
        guard let s = o.topCandidates(1).first?.string else { return nil }
        let b = o.boundingBox
        // Vision's box is relative to the rendered (displayed) page. Undo the display
        // rotation so it lands in the same unrotated space as the text layer's boxes.
        func unrotate(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
            switch rot {
            case 90:  return CGPoint(x: 1 - v, y: u)
            case 180: return CGPoint(x: 1 - u, y: 1 - v)
            case 270: return CGPoint(x: v, y: 1 - u)
            default:  return CGPoint(x: u, y: v)
            }
        }
        let p1 = unrotate(b.minX, b.minY), p2 = unrotate(b.maxX, b.maxY)
        let nx = min(p1.x, p2.x), ny = min(p1.y, p2.y), nw = abs(p1.x - p2.x), nh = abs(p1.y - p2.y)
        let r = CGRect(x: box.minX + nx * box.width, y: box.minY + ny * box.height,
                       width: nw * box.width, height: nh * box.height)
        return Seen(text: s, rect: r)
    }
}

// ----------------------------------------------------------------- PDF mode
// One line of the PDF's text layer and where it sits on the page.
struct LayerLine { let text: String; let rect: CGRect? }

func layerLines(_ page: PDFPage) -> [LayerLine] {
    guard let s = page.string, !s.isEmpty else { return [] }
    let ns = s as NSString
    var out: [LayerLine] = []
    var pos = 0
    while pos < ns.length {
        let lineRange = ns.lineRange(for: NSRange(location: pos, length: 0))
        let line = ns.substring(with: lineRange).trimmingCharacters(in: .whitespacesAndNewlines)
        if !line.isEmpty {
            // Where the line is: the box of its selection. (Adding up characterBounds(at:) drifts by a
            // character per line, so further down a page a line got the box of the line after it.)
            var rect: CGRect? = nil
            var from = lineRange.location, to = lineRange.location + lineRange.length
            func blank(_ ch: unichar) -> Bool { ch == 32 || ch == 9 || ch == 10 || ch == 13 }
            while from < to, blank(ns.character(at: from)) { from += 1 }
            while to > from, blank(ns.character(at: to - 1)) { to -= 1 }
            if to > from, let b = page.selection(for: NSRange(location: from, length: to - from))?.bounds(for: page),
               b.width > 0, b.height > 0, b.origin.x.isFinite, b.origin.y.isFinite, b.width.isFinite, b.height.isFinite {
                rect = b
            }
            out.append(LayerLine(text: line, rect: rect))
        }
        if lineRange.length == 0 { break }
        pos = lineRange.location + lineRange.length
    }
    return out
}

/// Was this word of the text layer read on the rendered page? Exact, or off by a letter the
/// way the recognizer gets words wrong (two letters in a long word), or run together with its neighbour.
func wordSeen(_ w: String, _ local: Set<String>) -> Bool {
    if local.contains(w) { return true }
    let a = Array(w.unicodeScalars)
    if a.contains(where: { $0.value >= 0x0E00 }) {
        // Chinese, Japanese, Thai...: a whole line is one "word" and is never read letter for letter.
        // It counts as seen when most of its characters were read there.
        var chars = Set<Unicode.Scalar>()
        for t in local { chars.formUnion(t.unicodeScalars) }
        return Double(a.filter { chars.contains($0) }.count) / Double(a.count) >= 0.7
    }
    guard a.count >= 4 else { return false }
    let slack = a.count >= 8 ? 2 : 1
    for t in local {
        let c = Array(t.unicodeScalars)
        if c.count > a.count + slack {
            if t.contains(w) { return true }             // the recognizer joined two words
            continue
        }
        if c.count < a.count - slack { continue }
        var prev = Array(0...c.count)                    // edit distance, small strings only
        for i in 1...a.count {
            var cur = [i] + Array(repeating: 0, count: c.count)
            for j in 1...max(c.count, 1) where c.count > 0 {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == c[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        if prev[c.count] <= slack { return true }
    }
    return false
}

// Is this text-layer line visible on the rendered page? It must overlap a
// recognized line, and its words must have been seen nearby: where a line
// sits is never enough on its own (white text can be laid inside a heading).
func visible(_ line: LayerLine, seen: [Seen], pageWords: Set<String>) -> Bool {
    let w = words(line.text)
    guard let r = line.rect else {
        // No geometry (unusual): fall back to a page-wide word check.
        if w.isEmpty { return true }
        let unseen = w.filter { !pageWords.contains($0) }.count
        return !(unseen >= 2 && Double(unseen) / Double(w.count) > 0.5)
    }
    let grown = r.insetBy(dx: -r.height, dy: -r.height * 0.6)
    let near = seen.filter { $0.rect.intersects(grown) }
    if near.isEmpty { return false }                        // nothing can be seen where this line is
    if w.allSatisfy({ $0.count < 3 }) { return true }        // no words, or only 1-2 character tokens: nothing to compare
    var local = Set<String>()
    for s in near { local.formUnion(words(s.text)) }
    // A short line (one to three words): every real word in it must have been read there. This is what
    // stops one- and two-word white lines stacked over a heading, with or without a visible word as cover.
    if w.count <= 3 && w.contains(where: { $0.count >= 3 && !wordSeen($0, local) }) { return false }
    if w.count == 1 { return wordSeen(w[0], local) }
    let unseen = w.filter { !local.contains($0) }.count
    // Fine print: the recognizer misreads some of it, so a few unseen words are fine, but a small line
    // whose words were almost all not seen is dropped, however few words it has.
    if r.height < 7 { return !(Double(unseen) / Double(w.count) > 0.7) }
    return !(unseen >= 2 && Double(unseen) / Double(w.count) > 0.5)
}

// Words of a text-layer line that were not seen anywhere near it: hidden
// words tacked onto the end of a visible line are cut off here.
func trimUnseenTail(_ line: LayerLine, seen: [Seen]) -> String {
    guard let r = line.rect else { return line.text }
    let small = r.height < 7                                 // fine print is misread more: only a clear miss counts there
    let grown = r.insetBy(dx: -r.height, dy: -r.height * 0.6)
    var local = Set<String>()
    for s in seen where s.rect.intersects(grown) { local.formUnion(words(s.text)) }
    // Walk the line's words from the end; drop a run of >= 3 unseen words at the tail.
    let tokens = line.text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
    var cut = tokens.count
    var unseenRun = 0
    for (k, t) in tokens.enumerated().reversed() {
        let ws = words(t)
        if ws.isEmpty { continue }
        if ws.allSatisfy({ small ? !wordSeen($0, local) : !local.contains($0) }) { unseenRun += 1; cut = k } else { break }
    }
    if unseenRun >= 3 && cut < tokens.count { return tokens[0..<cut].joined(separator: " ") }
    return line.text
}

// ---------------------------------------------------------------- rich mode
func isInvisible(_ attrs: [NSAttributedString.Key: Any]) -> Bool {
    if let font = attrs[.font] as? NSFont, font.pointSize < 6 { return true }      // too small for a person to read
    func rgb(_ c: NSColor?) -> NSColor? { c?.usingColorSpace(.sRGB) }
    let fg = rgb(attrs[.foregroundColor] as? NSColor) ?? NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
    if fg.alphaComponent < 0.15 { return true }
    // What's behind the text: its own highlight, else the shading of the paragraph,
    // table cell or box it sits in, else a white page.
    var behind = rgb(attrs[.backgroundColor] as? NSColor)
    if behind == nil, let para = attrs[.paragraphStyle] as? NSParagraphStyle {
        for block in para.textBlocks.reversed() {
            if let c = rgb(block.backgroundColor), c.alphaComponent > 0.5 { behind = c; break }
        }
    }
    let bg = behind ?? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    let d = abs(fg.redComponent - bg.redComponent) + abs(fg.greenComponent - bg.greenComponent) + abs(fg.blueComponent - bg.blueComponent)
    return d < 0.12                                     // text the same color as what's behind it
}

// ------------------------------------------------------------ HTML pre-pass
// A web page can hide text in ways that leave no trace on the text itself
// (invisible, see-through, pushed off the page, squeezed to nothing), and the
// page's own markup can switch off any rule added to it. So the page is
// rewritten before it is parsed: every tag is re-written in one plain form,
// comments and scripts are left out, every style="..." is decoded and tested,
// and the page's style sheets are read the way a browser's tokenizer reads
// them. A page that can't be read with certainty is refused (exit 2).
// Known limit: text covered by an opaque element laid on top of it.

let numberRE = try! NSRegularExpression(pattern: "[-+]?(?:\\d+\\.?\\d*|\\.\\d+)(?:e[-+]?\\d+)?[a-z%]*", options: [])
let transformRE = try! NSRegularExpression(pattern: "(scale|translate)[a-z0-9]*\\(([^)]*)\\)?", options: [])

func rx(_ pattern: String, _ text: String) -> Bool {
    text.range(of: pattern, options: [.regularExpression]) != nil
}

/// Every number in a CSS value with its unit: "-9999px" -> (-9999, "px").
func cssNumbers(_ v: String) -> [(Double, String)] {
    let ns = v as NSString
    var out: [(Double, String)] = []
    for m in numberRE.matches(in: v, range: NSRange(location: 0, length: ns.length)).prefix(64) {
        let t = ns.substring(with: m.range)
        var cut = t.endIndex
        while cut > t.startIndex, let c = t[t.index(before: cut)].asciiValue, (c >= 97 && c <= 122) || c == 37 { cut = t.index(before: cut) }
        if let d = Double(String(t[..<cut])) { out.append((d, String(t[cut...]))) }
    }
    return out
}

/// "a:b;c:d" -> [(a, b), (c, d)], trimmed, runs of blanks made one space.
func cssDeclarations(_ d: String) -> [(String, String)] {
    d.split(separator: ";").compactMap { piece -> (String, String)? in
        guard let c = piece.firstIndex(of: ":") else { return nil }
        let p = piece[..<c].trimmingCharacters(in: .whitespacesAndNewlines)
        let v = piece[piece.index(after: c)...].trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return (p, v)
    }
}

/// Do these declarations (lower case, escapes already decoded) hide what they apply to?
/// Invisible, see-through, tiny, moved or shrunk away, squeezed or clipped away.
func hides(_ d: String) -> Bool {
    var clipped = false, tinyBox = false
    for (p, v) in cssDeclarations(d) {
        let viaFunction = v.contains("var(") || v.contains("env(") || v.contains("attr(")
        let computed = v.contains("calc(") || v.contains("min(") || v.contains("max(") || v.contains("clamp(")
        let ns = cssNumbers(v)
        let reset = ["inherit", "initial", "unset", "revert", "none", "normal", "auto", ""].contains(v)
        switch p {
        case "visibility", "content-visibility":
            if v.contains("hidden") || v.contains("collapse") || viaFunction { return true }
        case "opacity", "-webkit-opacity", "zoom":
            if viaFunction || computed { return true }
            if let n = ns.first, (n.1 == "%" ? n.0 / 100 : n.0) < 0.1 { return true }
        case "font-size":
            if let n = ns.first, !viaFunction, !computed {
                if n.0 <= 0 { return true }
                if (n.1 == "px" || n.1 == "pt" || n.1 == "") && n.0 < 4 { return true }
                if (n.1 == "em" || n.1 == "rem") && n.0 < 0.25 { return true }
                if n.1 == "%" && n.0 < 25 { return true }
            }
        case "font-size-adjust":
            if !reset { return true }
        case "color":
            if v.contains("transparent") { return true }
            let faint = "(0|0?\\.0\\d*|0*\\.?0*%|[\\d.]+e-([2-9]|\\d\\d+))"                              // an alpha under 0.1
            if rx("/\\s*" + faint + "\\s*\\)", v) || rx("\\(([^,()]*,){3}\\s*" + faint + "\\s*\\)", v) { return true }
            if rx("#([0-9a-f]{3}[01]|[0-9a-f]{6}[01][0-9a-f])(?![0-9a-f])", v) { return true }              // #rgba / #rrggbbaa, see-through
        case "-webkit-text-fill-color":
            if !["inherit", "initial", "unset", "revert", "currentcolor", ""].contains(v) { return true }
        case "transform", "-webkit-transform", "scale", "translate":
            if viaFunction || computed { return true }
            if v.contains("matrix") || v.contains("rotatex") || v.contains("rotatey") || v.contains("rotate3d") || v.contains("perspective") { return true }
            if p == "scale" { if ns.contains(where: { abs($0.0) < 0.1 }) { return true } }
            else if p == "translate" { if ns.contains(where: { abs($0.0) >= 100 }) { return true } }
            else {
                let nv = v as NSString
                for m in transformRE.matches(in: v, range: NSRange(location: 0, length: nv.length)).prefix(32) {
                    let args = cssNumbers(nv.substring(with: m.range(at: 2)))
                    if nv.substring(with: m.range(at: 1)) == "scale" { if args.isEmpty || args.contains(where: { abs($0.0) < 0.1 }) { return true } }
                    else if args.contains(where: { abs($0.0) >= 100 }) { return true }
                }
            }
        case "left", "right", "top", "bottom", "inset", "inset-inline", "inset-block", "inset-inline-start", "inset-inline-end",
             "inset-block-start", "inset-block-end", "text-indent":
            if viaFunction || computed { return true }
            if ns.contains(where: { $0.0 <= -100 || abs($0.0) >= 1000 }) { return true }
        case "clip":
            if v.contains("rect(") || viaFunction { return true }
        case "clip-path", "-webkit-clip-path", "mask", "mask-image", "-webkit-mask", "-webkit-mask-image":
            if !reset { return true }
        case "filter", "-webkit-filter":
            if v.contains("opacity(") || viaFunction { return true }
        case "overflow", "overflow-x", "overflow-y", "overflow-block", "overflow-inline":
            if v.contains("hidden") || v.contains("clip") || viaFunction { clipped = true }
        case "height", "width", "max-height", "max-width", "block-size", "inline-size", "max-block-size", "max-inline-size":
            if let n = ns.first, !viaFunction, !computed, n.0 <= 0 || (n.0 <= 1 && (n.1 == "px" || n.1 == "pt" || n.1 == "")) { tinyBox = true }
        default:
            if p.hasPrefix("margin") { if ns.contains(where: { $0.0 <= -100 || $0.0 >= 5000 }) { return true } }
            else if p.hasPrefix("padding") { if ns.contains(where: { $0.0 >= 5000 }) { return true } }
        }
    }
    return clipped && tinyBox
}

/// The older, blunter test for a style="..." value, kept so nothing that was dropped before gets through now.
func hidesBluntly(_ d: String) -> Bool {
    let c = d.replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
    for t in ["visibility:hidden", "visibility:collapse", "font-size:0", "font-size:.", "font-size:1p", "font-size:2p", "font-size:3p",
              "left:-", "top:-", "text-indent:-", "margin-left:-9", "height:0", "width:0", "clip:", "clip-path:", "transform:scale(0"] where c.contains(t) { return true }
    return rx("opacity:(0(?!\\.)|0\\.0|\\.0)", c)
}

struct CSSRead {
    var css = ""                 // the style text to hand on: no comments, no "!important", no "<"
    var declarations = ""        // style="...": its declarations, lower case, escapes decoded
    var hiding: [String] = []    // style sheet: selectors whose rule hides what it matches
}

/// Reads CSS the way a browser's tokenizer does (comments, strings, url(), backslash escapes), so a
/// rule can't be spelled in a way the browser understands and this doesn't. `inline` = a style="..." value.
func readCSS(_ text: String, inline: Bool) -> CSSRead {
    struct Frame { var sels: [String]; var wrapper: Bool; var decl: [Unicode.Scalar]; var dropFrom: Int }
    let u = Array(text.unicodeScalars), n = u.count
    var out: [Unicode.Scalar] = [], raw: [Unicode.Scalar] = [], plain: [Unicode.Scalar] = []
    var stack: [Frame] = inline ? [Frame(sels: [], wrapper: false, decl: [], dropFrom: -1)] : []
    var found: [String] = []
    var stmtStart = 0, i = 0
    func isHex(_ c: Unicode.Scalar) -> Bool { (c.value >= 48 && c.value <= 57) || (c.value >= 65 && c.value <= 70) || (c.value >= 97 && c.value <= 102) }
    func isWS(_ c: Unicode.Scalar) -> Bool { c == " " || c == "\t" || c == "\n" || c == "\r" || c == "\u{c}" }
    func isIdent(_ c: Unicode.Scalar) -> Bool { c == "-" || c == "_" || c.value >= 128 || (c.value >= 48 && c.value <= 57) || (c.value >= 65 && c.value <= 90) || (c.value >= 97 && c.value <= 122) }
    func lower(_ c: Unicode.Scalar) -> Unicode.Scalar { c.value >= 65 && c.value <= 90 ? Unicode.Scalar(c.value + 32)! : c }
    func keep(_ c: Unicode.Scalar) {                    // "<" never goes out as itself: it could end the <style> element
        if c == "<" { for x in "\\3c ".unicodeScalars { out.append(x); raw.append(x) } } else { out.append(c); raw.append(c) }
    }
    func str(_ a: [Unicode.Scalar]) -> String { var s = String.UnicodeScalarView(); s.append(contentsOf: a); return String(s) }
    func trimmed(_ a: [Unicode.Scalar]) -> String { str(a).trimmingCharacters(in: .whitespacesAndNewlines) }
    /// One escape starting at the backslash at `at`: (the character it stands for, index after it).
    func escape(_ at: Int) -> (Unicode.Scalar, Int)? {
        guard at + 1 < n else { return nil }
        let d = u[at + 1]
        if d == "\n" || d == "\r" || d == "\u{c}" { return nil }
        if isHex(d) {
            var j = at + 1, val: UInt32 = 0, k = 0
            while j < n, k < 6, isHex(u[j]) { val = val * 16 + UInt32(String(u[j]), radix: 16)!; j += 1; k += 1 }
            if j < n, isWS(u[j]) { j += (u[j] == "\r" && j + 1 < n && u[j + 1] == "\n") ? 2 : 1 }
            return ((val == 0 ? nil : Unicode.Scalar(val)) ?? "\u{FFFD}", j)
        }
        return (d, at + 2)
    }
    func splitSelectors(_ s: String) -> [String] {      // on commas that are not inside (), [] or a string
        var parts: [String] = [], cur = "", depth = 0, quote: Character? = nil, esc = false
        for ch in s {
            if esc { cur.append(ch); esc = false; continue }
            if ch == "\\" { cur.append(ch); esc = true; continue }
            if let q = quote { cur.append(ch); if ch == q { quote = nil }; continue }
            if ch == "\"" || ch == "'" { quote = ch }
            else if ch == "(" || ch == "[" { depth += 1 }
            else if ch == ")" || ch == "]" { depth -= 1 }
            else if ch == "," && depth == 0 { parts.append(cur); cur = ""; continue }
            cur.append(ch)
        }
        parts.append(cur)
        return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    func closeRule(_ f: Frame, _ last: [Unicode.Scalar]) {
        if f.wrapper {
            // Declarations straight inside a nested @media and the like belong to the rule around it.
            if let k = stack.lastIndex(where: { !$0.wrapper }) { stack[k].decl += last + [";"] }
        } else if !inline {
            let decl = str(f.decl + last)
            let hide = hides(decl)
            for sel in f.sels {
                var s = sel
                // p::first-line { color: ... } can blank a one-line paragraph: judge the paragraph itself.
                if s.range(of: "::?first-line\\s*$", options: [.regularExpression, .caseInsensitive]) != nil {
                    guard hide || rx("(^|;)\\s*(color|font|font-size|opacity|-webkit-text-fill-color)\\s*:", decl) else { continue }
                    s = s.replacingOccurrences(of: "::?first-line\\s*$", with: "", options: [.regularExpression, .caseInsensitive])
                    if s.isEmpty { s = "*" }
                } else if !hide { continue }
                found.append(s)
            }
        }
        if f.dropFrom >= 0 { out.removeSubrange(f.dropFrom...) }
    }
    while i < n {
        let c = u[i]
        if c == "/" && i + 1 < n && u[i + 1] == "*" {                    // comment: gone, as in a browser
            var j = i + 2
            while j + 1 < n && !(u[j] == "*" && u[j + 1] == "/") { j += 1 }
            i = j + 1 < n ? j + 2 : n
            keep(" "); plain.append(" ")
            continue
        }
        if c == "\\" {
            if let (ch, j) = escape(i) {
                if u[i..<j].contains("<") { for x in "\\3c ".unicodeScalars { out.append(x); raw.append(x) } }
                else { out.append(contentsOf: u[i..<j]); raw.append(contentsOf: u[i..<j]) }
                plain.append(lower(ch))
                i = j
            } else if i + 1 >= n { i += 1 }                               // a lone backslash at the very end
            else { keep(c); plain.append(c); i += 1 }
            continue
        }
        if c == "\"" || c == "'" {                                        // string: ends at its quote or at the line end
            var j = i + 1
            while j < n && u[j] != c && u[j] != "\n" && u[j] != "\r" && u[j] != "\u{c}" { j += (u[j] == "\\" && j + 1 < n) ? 2 : 1 }
            let end = min(n, (j < n && u[j] == c) ? j + 1 : j)
            for x in u[i..<end] { keep(x); plain.append(lower(x)) }
            i = end
            continue
        }
        if c == "!" {                                                     // "!important" is taken out: only the rules added here may have it
            var j = i + 1, word: [Unicode.Scalar] = []
            while j < n {
                if isWS(u[j]) { j += 1 }
                else if u[j] == "/" && j + 1 < n && u[j + 1] == "*" {
                    j += 2
                    while j + 1 < n && !(u[j] == "*" && u[j + 1] == "/") { j += 1 }
                    j = j + 1 < n ? j + 2 : n
                } else { break }
            }
            while j < n && word.count < 12 {
                if u[j] == "\\", let (ch, k) = escape(j) { word.append(lower(ch)); j = k }
                else if isIdent(u[j]) { word.append(lower(u[j])); j += 1 }
                else { break }
            }
            if str(word) == "important" { i = j; continue }
        }
        if c == "(" && plain.count >= 3 && str(Array(plain.suffix(3))) == "url" && (plain.count == 3 || !isIdent(plain[plain.count - 4])) {
            var j = i + 1
            while j < n && isWS(u[j]) { j += 1 }
            if !(j < n && (u[j] == "\"" || u[j] == "'")) {               // url(without quotes): one token up to ")"
                while j < n && u[j] != ")" { j += (u[j] == "\\" && j + 1 < n) ? 2 : 1 }
                let end = min(n, j + 1)
                for x in u[i..<end] { keep(x) }
                plain.append(contentsOf: "()".unicodeScalars)
                i = end
                continue
            }
        }
        if c == "{" && !inline {
            let preludeRaw = trimmed(raw), preludePlain = trimmed(plain)
            var frame = Frame(sels: [], wrapper: false, decl: [], dropFrom: -1)
            if preludePlain.hasPrefix("@") {
                frame.wrapper = true
                if preludePlain.hasPrefix("@font-face") { frame.dropFrom = stmtStart }        // a font can draw every letter blank
            } else if let k = stack.lastIndex(where: { !$0.wrapper }) {
                // A rule nested in another rule. Its selector alone covers at least as much as the nested one.
                for s in splitSelectors(preludeRaw) {
                    if s == "&" { frame.sels += stack[k].sels }
                    else {
                        var t = s.replacingOccurrences(of: "&", with: ":is(*)")
                        if let f = t.first, f == ">" || f == "+" || f == "~" { t = "* " + t }
                        frame.sels.append(t)
                    }
                }
            } else { frame.sels = splitSelectors(preludeRaw) }
            keep(c)
            stack.append(frame)
            raw = []; plain = []; stmtStart = out.count; i += 1
            continue
        }
        if c == "}" && !inline {
            keep(c)
            if let f = stack.popLast() { closeRule(f, plain) }
            raw = []; plain = []; stmtStart = out.count; i += 1
            continue
        }
        if c == ";" {
            if let k = stack.lastIndex(where: { !$0.wrapper }) { stack[k].decl += plain + [";"] }
            if stack.isEmpty && trimmed(plain).hasPrefix("@import") {
                if str(plain.filter { !isWS($0) }).contains("data:") { exit(2) }     // a style sheet packed into the link: not read here, so not checked
                out.removeSubrange(stmtStart...)                                      // no outside style sheets
            } else { keep(c) }
            raw = []; plain = []; stmtStart = out.count; i += 1
            continue
        }
        keep(c); plain.append(lower(c)); i += 1
    }
    if inline { return CSSRead(css: str(out), declarations: str(stack[0].decl + plain), hiding: []) }
    if stack.isEmpty && trimmed(plain).hasPrefix("@import") {
        if str(plain.filter { !isWS($0) }).contains("data:") { exit(2) }
        out.removeSubrange(stmtStart...)
    }
    while let f = stack.popLast() { closeRule(f, plain); plain = []; out.append("}") }                    // the file ended inside a rule
    return CSSRead(css: str(out), declarations: "", hiding: found)
}

/// A selector that can be written into a rule of its own without swallowing the rules after it.
func soundSelector(_ s: String) -> Bool {
    var depth = 0, quote: Character? = nil, esc = false
    for ch in s {
        if esc { esc = false; continue }
        if ch == "\\" { esc = true; continue }
        if let q = quote { if ch == q { quote = nil } else if ch == "\n" { return false }; continue }
        if ch == "\"" || ch == "'" { quote = ch }
        else if ch == "(" || ch == "[" { depth += 1 }
        else if ch == ")" || ch == "]" { depth -= 1; if depth < 0 { return false } }
        else if ch == "{" || ch == "}" || ch == ";" || ch == "<" { return false }
    }
    return depth == 0 && quote == nil && !esc
}

let htmlEntities: [String: String] = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "AMP": "&", "LT": "<", "GT": ">", "QUOT": "\"",
    "apos": "'", "nbsp": "\u{a0}", "colon": ":", "semi": ";", "Tab": "\t", "NewLine": "\n", "excl": "!", "lpar": "(", "rpar": ")",
    "period": ".", "comma": ",", "num": "#", "percnt": "%", "sol": "/", "bsol": "\\", "lowbar": "_", "ast": "*", "plus": "+", "equals": "=",
    "lbrace": "{", "lcub": "{", "rbrace": "}", "rcub": "}"]
let legacyEntities: Set<String> = ["amp", "lt", "gt", "quot", "nbsp", "AMP", "LT", "GT", "QUOT"]        // also read without the ";"

/// Character references in an attribute value, decoded. One this doesn't know stays as written and is
/// handed on as plain text, so the reader can never see a different style than the one tested here.
func decodeEntities(_ s: String) -> String {
    guard s.contains("&") else { return s }
    let u = Array(s.unicodeScalars), n = u.count
    var out = String.UnicodeScalarView(), i = 0
    while i < n {
        guard u[i] == "&", i + 1 < n else { out.append(u[i]); i += 1; continue }
        var j = i + 1
        if u[j] == "#" {
            j += 1
            let hex = j < n && (u[j] == "x" || u[j] == "X")
            if hex { j += 1 }
            var val: UInt32 = 0, k = 0
            while j < n, u[j].isASCII, let d = UInt32(String(u[j]), radix: hex ? 16 : 10) { val = min(val * (hex ? 16 : 10) + d, 0x110000); j += 1; k += 1 }
            if k > 0 {
                if j < n && u[j] == ";" { j += 1 }
                out.append((val == 0 ? nil : Unicode.Scalar(val)) ?? "\u{FFFD}")
                i = j
                continue
            }
        } else {
            var name = ""
            while j < n, name.count < 10, u[j].isASCII, u[j].properties.isAlphabetic { name.unicodeScalars.append(u[j]); j += 1 }
            // Without its ";" an old-style name counts only when no letter, digit or "=" follows (attribute rule).
            let ended = j < n && u[j] == ";"
            let bare = legacyEntities.contains(name) && !(j < n && (u[j] == "=" || (u[j].isASCII && u[j].properties.numericType != nil)))
            if let rep = htmlEntities[name], ended || bare {
                if j < n && u[j] == ";" { j += 1 }
                out.append(contentsOf: rep.unicodeScalars)
                i = j
                continue
            }
        }
        out.append(u[i]); i += 1
    }
    return String(out)
}

func escapeAttribute(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "<", with: "&lt;")
}

let hideStyle = "display:none !important"
// Elements whose text a browser does not show: fallback content, collapsed or off-screen pieces.
let unseenTags: Set<String> = ["canvas", "svg", "select", "template", "object", "datalist", "audio", "video", "progress", "meter", "mphantom"]
// Their content is text to the parser, not markup; none of it is shown as page text.
let droppedRawTags: Set<String> = ["script", "textarea", "iframe", "noembed", "noframes", "noscript", "title"]
// Tags that pull in outside styles or change how the page is read: left out.
let droppedTags: Set<String> = ["link", "meta", "base", "embed", "frame"]
let maxHTMLBytes = 8_000_000
let maxHidingSelectors = 50_000

/// The page rewritten so that nothing in it can hide text from the checks. Exits with 2 when it can't be sure.
func cleanHTML(_ data: Data) -> Data {
    if data.count > maxHTMLBytes { exit(2) }                               // too big to check fully: refuse, don't skip
    if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) || data.prefix(4096).contains(0) { exit(2) }   // UTF-16/32: not read as written
    // One reading of the bytes for the checks and for the parser: UTF-8, with control characters
    // (which can switch some old encodings mid-file) taken out.
    let b = Array(String(decoding: data, as: UTF8.self).utf8).filter { $0 >= 32 ? $0 != 127 : ($0 == 9 || $0 == 10 || $0 == 12 || $0 == 13) }
    let n = b.count
    var out: [UInt8] = [], doctype: [UInt8] = [], selectors: [String] = [], sawContent = false
    out.reserveCapacity(n + 1024)
    func ws(_ c: UInt8) -> Bool { c == 32 || c == 9 || c == 10 || c == 12 || c == 13 }
    func alpha(_ c: UInt8) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) }
    func low(_ c: UInt8) -> UInt8 { c >= 65 && c <= 90 ? c + 32 : c }
    func has(_ at: Int, _ s: String) -> Bool {          // ASCII, case-insensitive
        let t = Array(s.utf8)
        guard at + t.count <= n else { return false }
        for k in 0..<t.count where low(b[at + k]) != t[k] { return false }
        return true
    }
    func find(_ s: String, from: Int) -> Int? {
        let t = Array(s.utf8)
        guard !t.isEmpty, from + t.count <= n else { return nil }
        var k = from
        while k + t.count <= n {
            if b[k] == t[0] || low(b[k]) == t[0], has(k, s) { return k }
            k += 1
        }
        return nil
    }
    func put(_ s: String) { out.append(contentsOf: Array(s.utf8)) }
    /// The end tag of a raw-text element (</name followed by a blank, "/" or ">"): (where it starts, index after its ">").
    func rawEnd(_ name: String, from: Int) -> (Int, Int)? {
        var k = from
        while let at = find("</" + name, from: k) {
            let after = at + 2 + name.utf8.count
            if after < n, ws(b[after]) || b[after] == 47 || b[after] == 62 {
                guard let gt = b[after...].firstIndex(of: 62) else { return nil }
                return (at, gt + 1)
            }
            k = at + 2
        }
        return nil
    }
    struct Tag { var name = ""; var attrs: [(String, [UInt8])] = []; var selfClosing = false; var end = 0 }
    /// One tag, read the way the HTML standard's tokenizer reads it. nil = the file ends inside it.
    func readTag(_ start: Int) -> Tag? {
        var t = Tag(), j = start, name: [UInt8] = []
        while j < n, !ws(b[j]), b[j] != 47, b[j] != 62 { name.append(low(b[j])); j += 1 }
        t.name = String(decoding: name, as: UTF8.self)
        while true {
            while j < n, ws(b[j]) { j += 1 }
            guard j < n else { return nil }
            if b[j] == 62 { t.end = j + 1; return t }
            if b[j] == 47 {
                j += 1
                guard j < n else { return nil }
                if b[j] == 62 { t.selfClosing = true; t.end = j + 1; return t }
                continue
            }
            var an: [UInt8] = [low(b[j])]                                 // an attribute name may begin with "="
            j += 1
            while j < n, !ws(b[j]), b[j] != 47, b[j] != 62, b[j] != 61 { an.append(low(b[j])); j += 1 }
            while j < n, ws(b[j]) { j += 1 }
            guard j < n else { return nil }
            var value: [UInt8] = []
            if b[j] == 61 {
                j += 1
                while j < n, ws(b[j]) { j += 1 }
                guard j < n else { return nil }
                if b[j] == 34 || b[j] == 39 {
                    let q = b[j]
                    guard let close = b[(j + 1)...].firstIndex(of: q) else { return nil }
                    value = Array(b[(j + 1)..<close]); j = close + 1
                } else if b[j] != 62 {
                    let from = j
                    while j < n, !ws(b[j]), b[j] != 62 { j += 1 }
                    value = Array(b[from..<j])
                }
            }
            let key = String(decoding: an, as: UTF8.self)
            if !t.attrs.contains(where: { $0.0 == key }) { t.attrs.append((key, value)) }      // the first one counts, as in a browser
        }
    }
    func plainName(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.allSatisfy { ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 || $0 == 95 || $0 == 58 || $0 == 46 }
    }
    var i = 0
    while i < n {
        if b[i] != 60 {
            if !ws(b[i]) { sawContent = true }
            out.append(b[i]); i += 1
            continue
        }
        if has(i, "<!--") {                                               // comments are left out
            let j = i + 4
            if j < n, b[j] == 62 { i = j + 1; continue }
            if j + 1 < n, b[j] == 45, b[j + 1] == 62 { i = j + 2; continue }
            var k = j, end = -1
            while k + 2 < n {
                if b[k] == 45, b[k + 1] == 45 {
                    if b[k + 2] == 62 { end = k + 3; break }
                    if b[k + 2] == 33, k + 3 < n, b[k + 3] == 62 { end = k + 4; break }
                }
                k += 1
            }
            if end < 0 { exit(2) }                                         // never closed: it would swallow the rest, rules included
            i = end
            continue
        }
        if i + 1 < n, b[i + 1] == 33 || b[i + 1] == 63 {                  // <!DOCTYPE>, <![CDATA[, <?...>: gone up to ">"
            guard let gt = b[i...].firstIndex(of: 62) else { exit(2) }
            if has(i, "<!doctype"), !sawContent, doctype.isEmpty { doctype = Array(b[i...gt]) }   // kept: it decides how lenient the parser is
            sawContent = true
            i = gt + 1
            continue
        }
        let closing = i + 1 < n && b[i + 1] == 47
        if closing, i + 2 < n, !alpha(b[i + 2]) {
            if b[i + 2] == 62 { i += 3; continue }                         // "</>" is nothing
            guard let gt = b[i...].firstIndex(of: 62) else { exit(2) }
            i = gt + 1
            continue
        }
        guard i + (closing ? 2 : 1) < n, alpha(b[i + (closing ? 2 : 1)]) else {
            put("&lt;"); sawContent = true; i += 1                        // a "<" that starts no tag is text
            continue
        }
        guard var tag = readTag(i + (closing ? 2 : 1)) else { exit(2) }    // the file ends inside a tag
        sawContent = true
        i = tag.end
        if tag.attrs.count > 500 { exit(2) }
        if !plainName(tag.name) {                                          // an odd name is an unknown inline element; its end tag is left
            if closing { continue }                                        // out, so at worst it stays open (and hidden) longer
            tag.name = "x-odd"
        }
        if tag.name == "plaintext" { exit(2) }                             // turns the rest of the file into text, the rules included
        if droppedTags.contains(tag.name) || droppedRawTags.contains(tag.name) || tag.name == "style" || tag.name == "xmp" {
            if closing { continue }
        } else if closing { put("</" + tag.name + ">"); continue }
        if droppedTags.contains(tag.name) {
            // <link href="data:text/css,..."> is a style sheet this never reads: refuse rather than miss its rules.
            for (key, value) in tag.attrs where key == "href" || key == "src" {
                let v = decodeEntities(String(decoding: value, as: UTF8.self)).lowercased().filter { !$0.isWhitespace }
                if v.hasPrefix("data:") || v.hasPrefix("blob:") { exit(2) }
            }
            continue
        }
        if tag.name == "script" {
            // A script can hold "<!-- <script> ... </script> -->": that inner </script> does not end it.
            var k = i, mode = 0, end = -1
            func named(_ at: Int, _ s: String) -> Bool { has(at, s) && at + s.utf8.count < n && (ws(b[at + s.utf8.count]) || b[at + s.utf8.count] == 47 || b[at + s.utf8.count] == 62) }
            while k < n {
                if b[k] == 60 {
                    if mode == 0, has(k, "<!--") { mode = 1; k += 4; continue }
                    if mode == 1, named(k, "<script") { mode = 2 }
                    else if named(k, "</script") {
                        if mode == 2 { mode = 1 } else { end = k; break }
                    }
                } else if mode > 0, b[k] == 45, has(k, "-->") { mode = 0 }
                k += 1
            }
            guard end >= 0, let gt = b[end...].firstIndex(of: 62) else { exit(2) }
            i = gt + 1
            continue
        }
        if droppedRawTags.contains(tag.name) {
            guard let (_, after) = rawEnd(tag.name, from: i) else {
                if tag.name == "textarea" || tag.name == "title" { exit(2) }
                i = n                                                      // an unclosed <noscript>, <iframe>...: a browser shows nothing after it
                continue
            }
            i = after
            continue
        }
        if tag.name == "style" || tag.name == "xmp" {
            guard let (at, after) = rawEnd(tag.name, from: i) else { exit(2) }
            let body = String(decoding: b[i..<at], as: UTF8.self)
            i = after
            if tag.name == "xmp" {
                put("<pre>" + body.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;") + "</pre>")
                continue
            }
            let read = readCSS(body, inline: false)
            for s in read.hiding {
                if s.count > 1000 { exit(2) }
                if ["html", "body", "*", ":root", "html body"].contains(s.lowercased()) || !soundSelector(s) { continue }
                selectors.append(s)
            }
            if selectors.count > maxHidingSelectors { exit(2) }
            // A style element with another type is not a style sheet in a browser: its rules are not handed on.
            let type = tag.attrs.first(where: { $0.0 == "type" }).map { String(decoding: $0.1, as: UTF8.self).lowercased() } ?? ""
            if type.isEmpty || type == "text/css" {
                let media = tag.attrs.first(where: { $0.0 == "media" }).map { " media=\"" + escapeAttribute(decodeEntities(String(decoding: $0.1, as: UTF8.self))) + "\"" } ?? ""
                put("<style" + media + ">" + read.css + "</style>")
            }
            continue
        }
        var unseen = unseenTags.contains(tag.name)
        if (tag.name == "details" || tag.name == "dialog") && !tag.attrs.contains(where: { $0.0 == "open" }) { unseen = true }
        var text = "<" + tag.name
        var style: String? = nil
        for (key, value) in tag.attrs {
            let v = String(decoding: value, as: UTF8.self)
            if key == "style" { style = v; continue }
            if key == "hidden" || key == "mathcolor" || key == "mathsize" || key == "mathbackground" { unseen = true }
            if key == "aria-hidden" && decodeEntities(v).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true" { unseen = true }
            if !plainName(key) || key.hasPrefix("on") || key == "srcdoc" { continue }
            text += " " + key + "=\"" + v.replacingOccurrences(of: "\"", with: "&quot;") + "\""
        }
        if let s = style, !unseen {
            let read = readCSS(decodeEntities(s), inline: true)
            if hides(read.declarations) || hidesBluntly(read.declarations) { unseen = true }
            else { text += " style=\"" + escapeAttribute(read.css) + "\"" }
        }
        if unseen { text += " style=\"" + hideStyle + "\"" }
        put(text + (tag.selfClosing ? "/>" : ">"))
    }
    // The hiding rules go first and last, each in a rule (and element) of its own, so nothing in the page can void them.
    var block = "<style>"
    for sel in ["[hidden]", "[aria-hidden=\"true\" i]", "details:not([open])", "dialog:not([open])"] + unseenTags.sorted() {
        block += sel + "{" + hideStyle + "}\n"
    }
    block += "</style>"
    let apart = selectors.count <= 2000
    if !apart { block += "<style>" }
    for sel in selectors { block += (apart ? "<style>" : "") + sel + "{" + hideStyle + "}" + (apart ? "</style>" : "\n") }
    if !apart { block += "</style>" }
    var page = doctype
    page.append(contentsOf: Array(("<meta charset=\"utf-8\">" + block).utf8))
    page.append(contentsOf: out)
    page.append(contentsOf: Array(block.utf8))
    return Data(page)
}

if CommandLine.arguments.count > 2 && CommandLine.arguments[1] == "--rich" {
    let url = URL(fileURLWithPath: CommandLine.arguments[2])
    // (.webarchive is not read: it is a web page in a wrapper this can't rewrite first.)
    let types: [String: NSAttributedString.DocumentType] = [
        "docx": .officeOpenXML, "doc": .docFormat, "rtf": .rtf, "rtfd": .rtfd, "odt": .openDocument,
        "html": .html, "htm": .html, "wordml": .wordML]
    guard let type = types[url.pathExtension.lowercased()] else { exit(2) }
    var opts: [NSAttributedString.DocumentReadingOptionKey: Any] = [.documentType: type]
    var loaded: NSAttributedString?
    if type == .html {
        opts[.timeout] = 5                               // and the sandbox blocks any network anyway
        opts[.characterEncoding] = String.Encoding.utf8.rawValue
        guard let data = try? Data(contentsOf: url) else { exit(2) }
        loaded = try? NSAttributedString(data: cleanHTML(data), options: opts, documentAttributes: nil)
    } else {
        loaded = try? NSAttributedString(url: url, options: opts, documentAttributes: nil)
    }
    guard let a = loaded else { exit(2) }
    var kept = "", hiddenRuns = 0
    a.enumerateAttributes(in: NSRange(location: 0, length: a.length)) { attrs, range, stop in
        let piece = (a.string as NSString).substring(with: range)
        if isInvisible(attrs) && piece.trimmingCharacters(in: .whitespacesAndNewlines).count > 0 {
            hiddenRuns += 1
            kept += piece.filter { $0 == "\n" }             // keep line breaks so paragraphs don't merge
        } else {
            kept += piece
        }
        if kept.utf16.count > maxChars { stop.pointee = true }
    }
    emit(["hidden_runs": hiddenRuns, "text": kept])
}

guard CommandLine.arguments.count > 1 else { exit(2) }
guard let doc = PDFDocument(url: URL(fileURLWithPath: CommandLine.arguments[1])) else { exit(2) }
if doc.isLocked { exit(3) }

var out = ""
var ocrPages: [Int] = [], hiddenPages: [Int] = [], uncheckedPages: [Int] = [], unreadPages: [Int] = []
var hiddenLines = 0
let count = doc.pageCount
let toRead = min(count, maxPages)
var readCount = 0
for i in 0..<toRead {
    if out.utf16.count > maxChars { break }
    readCount = i + 1
    autoreleasepool {
        guard let page = doc.page(at: i) else { unreadPages.append(i + 1); return }
        let lines = layerLines(page)
        var text = ""
        if lines.allSatisfy({ words($0.text, min: 3).isEmpty }) {
            // Scanned page (no usable text layer): read it carefully.
            // (retry once: the first run of the recognizer can fail while it loads its model)
            var seen = recognize(page, accurate: true)
            if seen == nil || seen!.isEmpty { usleep(300_000); seen = recognize(page, accurate: true) }
            if let seen = seen, !seen.isEmpty {
                text = seen.map { $0.text }.joined(separator: "\n"); ocrPages.append(i + 1)
            } else { unreadPages.append(i + 1) }
        } else if let quick = recognize(page, accurate: false) {
            // Check every text-layer line against what the quick reader saw; if any
            // line looks hidden, confirm with the careful reader so ordinary
            // recognition mistakes don't throw away good text.
            func keep(_ seen: [Seen]) -> ([String], Int) {
                var pageWords = Set<String>()
                for s in seen { pageWords.formUnion(words(s.text)) }
                var kept: [String] = [], dropped = 0
                for l in lines {
                    if !visible(l, seen: seen, pageWords: pageWords) { dropped += 1; continue }
                    let t = trimUnseenTail(l, seen: seen)
                    if t.count < l.text.count { dropped += 1 }
                    kept.append(t)
                }
                return (kept, dropped)
            }
            var (kept, dropped) = keep(quick)
            if dropped > 0, let careful = recognize(page, accurate: true), !careful.isEmpty {
                (kept, dropped) = keep(careful + quick)        // a word either pass read on the page was there to be seen
            }
            if dropped > 0 { hiddenPages.append(i + 1); hiddenLines += dropped }
            text = kept.joined(separator: "\n")
        } else {
            // Couldn't render the page to check it: don't trust its text layer.
            uncheckedPages.append(i + 1)
        }
        if !text.isEmpty { out += "\n--- Page \(i + 1) ---\n" + text + "\n" }
    }
}

// "read" < "pages" means the pages after it were skipped (too many pages or too much text).
emit(["pages": count, "read": readCount, "ocr": ocrPages, "hidden": hiddenPages, "hidden_lines": hiddenLines,
      "unchecked": uncheckedPages, "unread": unreadPages, "text": out])
