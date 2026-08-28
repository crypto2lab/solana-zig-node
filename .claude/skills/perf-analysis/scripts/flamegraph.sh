#!/usr/bin/env python3
"""
flamegraph.py — render folded stack samples to a self-contained SVG flamegraph.

No network, no Perl, no dependencies beyond the Python standard library. This
exists so a profiling session never stalls on "the FlameGraph repo isn't
installed and this box has no internet".

Input format (Brendan Gregg's "folded stacks"), one line per unique stack:

    main;run;parse;memcpy 1234

Read from stdin or from files given as arguments.

Usage:
    perf script -i perf.data | flamegraph.py --fold-perf > out.svg
    cat out.folded | flamegraph.py --title "node, 30s @ 99Hz" > out.svg
    cat out.folded | flamegraph.py --inverted > icicle.svg
    cat out.folded | flamegraph.py --focus 'gossip' > gossip.svg

Options:
    --fold-perf       input is raw `perf script` output; fold it first
    --title TEXT      title shown at the top
    --subtitle TEXT   smaller line under the title
    --width N         image width in px (default 1400)
    --height N        frame height in px (default 16)
    --minwidth F      hide frames narrower than F px (default 0.1)
    --inverted        icicle layout, merged from the leaf up (finds diffuse costs)
    --reverse         alias for --inverted
    --focus SUBSTR    keep only stacks containing SUBSTR
    --prune SUBSTR    drop stacks containing SUBSTR
    --palette NAME    warm (default) | cold | mono
    --countname TEXT  what a count is (default "samples")
    --top N           also print the top N frames by self cost to stderr

The SVG has click-to-zoom, a text search (Ctrl-F inside the image, or the
"Search" link), and hover tooltips. Open it in any browser.
"""

import sys
import argparse
import html
import re
from collections import defaultdict

# --------------------------------------------------------------------------
# folding
# --------------------------------------------------------------------------


def fold_perf_script(lines):
    """Collapse `perf script` output into folded stacks.

    Handles the common layout:
        comm  pid/tid  timestamp:  period event:
                  ffffffff cafe symbol+0x12 (/path/to/dso)
                  ...
        <blank line ends the sample>
    """
    stacks = defaultdict(int)
    cur = []
    comm = None
    # a stack line starts with whitespace then a hex address
    frame_re = re.compile(r"^\s+[0-9a-fA-F]+\s+(.+?)(?:\s+\((.*)\))?$")

    def flush():
        nonlocal cur, comm
        if cur:
            frames = list(reversed(cur))
            if comm:
                frames.insert(0, comm)
            stacks[";".join(frames)] += 1
        cur = []
        comm = None

    for line in lines:
        line = line.rstrip("\n")
        if not line.strip():
            flush()
            continue
        if line.startswith("#"):
            continue
        m = frame_re.match(line)
        if m:
            sym = m.group(1).strip()
            dso = (m.group(2) or "").strip()
            # strip +0xoffset
            sym = re.sub(r"\+0x[0-9a-fA-F]+$", "", sym).strip()
            if sym in ("[unknown]", "??", ""):
                base = dso.rsplit("/", 1)[-1] if dso else "[unknown]"
                sym = "[unknown ({})]".format(base) if base else "[unknown]"
            if dso.startswith("[") or "/vmlinux" in dso or "kallsyms" in dso:
                sym += "_[k]"
            cur.append(sym)
        else:
            # header line: "comm  1234/1234 [000] 12345.678: 1 cycles:"
            flush()
            head = line.split()
            if head:
                # comm may contain spaces; take everything before the pid/tid token
                idx = 0
                for i, tok in enumerate(head):
                    if re.match(r"^\d+/\d+$", tok) or re.match(r"^\d+$", tok):
                        idx = i
                        break
                comm = "_".join(head[:idx]) if idx else head[0]
    flush()
    return ["{} {}".format(k, v) for k, v in stacks.items()]


def parse_folded(lines):
    stacks = []
    for line in lines:
        line = line.rstrip("\n")
        if not line.strip() or line.startswith("#"):
            continue
        try:
            stack, count = line.rsplit(" ", 1)
            n = int(float(count))
        except ValueError:
            continue
        if n <= 0:
            continue
        frames = [f for f in stack.split(";") if f]
        if frames:
            stacks.append((frames, n))
    return stacks


# --------------------------------------------------------------------------
# tree
# --------------------------------------------------------------------------


class Node:
    __slots__ = ("name", "total", "self_", "children")

    def __init__(self, name):
        self.name = name
        self.total = 0
        self.self_ = 0
        self.children = {}

    def child(self, name):
        c = self.children.get(name)
        if c is None:
            c = Node(name)
            self.children[name] = c
        return c


def build_tree(stacks, inverted=False):
    root = Node("all")
    for frames, n in stacks:
        seq = list(reversed(frames)) if inverted else frames
        root.total += n
        node = root
        for f in seq:
            node = node.child(f)
            node.total += n
        node.self_ += n
    return root


def flatten(root, width_px, frame_h, minwidth, inverted, total):
    """Yield (x, y, w, h, name, value) rectangles."""
    boxes = []
    max_depth = [0]

    def walk(node, depth, x0):
        w = node.total / total * width_px
        if w < minwidth:
            return
        max_depth[0] = max(max_depth[0], depth)
        boxes.append((x0, depth, w, node.name, node.total))
        cx = x0
        for name in sorted(node.children):
            c = node.children[name]
            cw = c.total / total * width_px
            walk(c, depth + 1, cx)
            cx += cw

    walk(root, 0, 0.0)
    return boxes, max_depth[0]


# --------------------------------------------------------------------------
# colors
# --------------------------------------------------------------------------


def color_for(name, palette):
    # deterministic hash so the same symbol keeps its color across renders
    h = 0
    for ch in name:
        h = (h * 131 + ord(ch)) & 0xFFFFFFFF
    v1 = ((h >> 8) & 0xFF) / 255.0
    v2 = ((h >> 16) & 0xFF) / 255.0

    lname = name.lower()
    if name.endswith("_[k]") or lname.startswith("[k"):
        # kernel frames: distinct blue-grey band regardless of palette
        return "rgb({},{},{})".format(int(90 + 40 * v1), int(120 + 50 * v2), 200)
    if palette == "cold":
        return "rgb({},{},{})".format(int(60 + 60 * v1), int(120 + 80 * v2), 220)
    if palette == "mono":
        g = int(120 + 90 * v1)
        return "rgb({},{},{})".format(g, g, g)
    # warm (default): red-orange-yellow, the classic flamegraph look
    r = 205 + int(50 * v1)
    g = int(30 + 200 * v2)
    b = int(20 + 45 * v1)
    return "rgb({},{},{})".format(r, g, b)


# --------------------------------------------------------------------------
# svg
# --------------------------------------------------------------------------

JS = """
var details, searching = false, matched = 0;
function init(){ details = document.getElementById("details"); }
function esc(s){ return s.replace(/&/g,"&amp;").replace(/</g,"&lt;"); }
function show(e,name,val,pct){
  details.firstChild.nodeValue = name + "  (" + val + " __COUNTNAME__, " + pct + "%)";
}
function clear(){ details.firstChild.nodeValue = "__DEFAULT_DETAILS__"; }
function zoom(node){
  var x0 = parseFloat(node.getAttribute("data-x"));
  var w0 = parseFloat(node.getAttribute("data-w"));
  var d0 = parseFloat(node.getAttribute("data-d"));
  var W = __WIDTH__, PAD = __PAD__;
  var groups = document.getElementsByClassName("f");
  var scale = (W - 2*PAD) / w0;
  for (var i=0;i<groups.length;i++){
    var g = groups[i];
    var x = parseFloat(g.getAttribute("data-x"));
    var w = parseFloat(g.getAttribute("data-w"));
    var d = parseFloat(g.getAttribute("data-d"));
    var r = g.getElementsByTagName("rect")[0];
    var t = g.getElementsByTagName("text")[0];
    if (x + w <= x0 || x >= x0 + w0 || d < d0){
      g.style.display = (d < d0 && x <= x0 && x + w >= x0 + w0) ? "" : "none";
      if (d < d0 && x <= x0 && x + w >= x0 + w0){
        r.setAttribute("x", PAD); r.setAttribute("width", W - 2*PAD);
        t.setAttribute("x", PAD + 3); trim(g, W - 2*PAD);
      }
      continue;
    }
    g.style.display = "";
    var nx = PAD + (x - x0) * scale;
    var nw = Math.max(w * scale, 0.1);
    r.setAttribute("x", nx); r.setAttribute("width", nw);
    t.setAttribute("x", nx + 3); trim(g, nw);
  }
}
function reset(){
  var W = __WIDTH__, PAD = __PAD__;
  var groups = document.getElementsByClassName("f");
  for (var i=0;i<groups.length;i++){
    var g = groups[i]; g.style.display = "";
    var x = parseFloat(g.getAttribute("data-x"));
    var w = parseFloat(g.getAttribute("data-w"));
    var r = g.getElementsByTagName("rect")[0];
    var t = g.getElementsByTagName("text")[0];
    r.setAttribute("x", PAD + x); r.setAttribute("width", Math.max(w,0.1));
    t.setAttribute("x", PAD + x + 3); trim(g, w);
  }
}
function trim(g, w){
  var t = g.getElementsByTagName("text")[0];
  var full = g.getAttribute("data-name");
  var chars = Math.floor(w / 6.2);
  if (chars < 3){ t.textContent = ""; return; }
  t.textContent = (full.length <= chars) ? full : full.substring(0, chars-2) + "..";
}
function search(){
  var term = prompt("Search (regex, case-insensitive):", "");
  if (term === null) return;
  if (term === ""){ clearSearch(); return; }
  var re; try { re = new RegExp(term, "i"); } catch(e){ alert("bad regex"); return; }
  var groups = document.getElementsByClassName("f");
  var hit = 0, total = parseFloat(document.getElementById("root").getAttribute("data-v"));
  var counted = {}, sum = 0;
  for (var i=0;i<groups.length;i++){
    var g = groups[i];
    var r = g.getElementsByTagName("rect")[0];
    if (re.test(g.getAttribute("data-name"))){
      r.setAttribute("fill", "#00b0ff"); hit++;
      var key = g.getAttribute("data-x") + ":" + g.getAttribute("data-d");
      sum += parseFloat(g.getAttribute("data-v"));
    } else {
      r.setAttribute("fill", g.getAttribute("data-color"));
    }
  }
  searching = true;
  details.firstChild.nodeValue = "Matched " + hit + " frames";
}
function clearSearch(){
  var groups = document.getElementsByClassName("f");
  for (var i=0;i<groups.length;i++){
    var g = groups[i];
    g.getElementsByTagName("rect")[0].setAttribute("fill", g.getAttribute("data-color"));
  }
  searching = false; clear();
}
document.addEventListener("keydown", function(e){
  if (e.ctrlKey && e.key === "f"){ e.preventDefault(); search(); }
  if (e.key === "Escape"){ clearSearch(); reset(); }
});
"""


def render(boxes, depth, total, args, order_note):
    W = args.width
    FH = args.height
    PAD = 10
    HEADER = 56 if args.subtitle else 42
    FOOTER = 26
    H = HEADER + (depth + 1) * FH + FOOTER + 6

    out = []
    a = out.append
    a('<?xml version="1.0" standalone="no"?>')
    a('<svg version="1.1" width="{}" height="{}" viewBox="0 0 {} {}" '
      'xmlns="http://www.w3.org/2000/svg" onload="init()">'.format(W, H, W, H))
    a('<style type="text/css">')
    a('  text { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; '
      'font-size: 11px; fill: #111; pointer-events: none; }')
    a('  #title { font-size: 15px; font-weight: 600; fill: #111; }')
    a('  #subtitle, #details, #ctl { font-size: 11px; fill: #444; }')
    a('  #ctl { pointer-events: all; cursor: pointer; fill: #06c; text-decoration: underline; }')
    a('  rect { stroke: rgba(255,255,255,0.55); stroke-width: 0.5; }')
    a('  g.f { cursor: pointer; }')
    a('  g.f:hover rect { stroke: #000; stroke-width: 1; }')
    a('  @media (prefers-color-scheme: dark) {')
    a('    #bg { fill: #14161a; } text { fill: #e6e6e6; } #title { fill: #f2f2f2; }')
    a('    #subtitle, #details { fill: #a9b1ba; } #ctl { fill: #6cb6ff; }')
    a('    rect { stroke: rgba(0,0,0,0.35); }')
    a('  }')
    a('</style>')
    a('<script type="text/ecmascript"><![CDATA[{}]]></script>'.format(
        JS.replace("__WIDTH__", str(W))
          .replace("__PAD__", str(PAD))
          .replace("__COUNTNAME__", args.countname)
          .replace("__DEFAULT_DETAILS__",
                   "Click a frame to zoom, Ctrl-F to search, Esc to reset.")))
    a('<rect id="bg" x="0" y="0" width="{}" height="{}" fill="#ffffff"/>'.format(W, H))
    a('<text id="title" x="{}" y="22">{}</text>'.format(PAD, html.escape(args.title)))
    if args.subtitle:
        a('<text id="subtitle" x="{}" y="38">{}</text>'.format(PAD, html.escape(args.subtitle)))
    a('<text id="ctl" x="{}" y="{}" onclick="search()">Search</text>'.format(W - 120, 22))
    a('<text id="ctl" x="{}" y="{}" onclick="reset();clearSearch()">Reset</text>'.format(W - 60, 22))
    a('<text id="details" x="{}" y="{}"> </text>'.format(PAD, H - 8))

    base_y = HEADER
    for (x, d, w, name, val) in boxes:
        if args.inverted:
            y = base_y + d * FH
        else:
            y = base_y + (depth - d) * FH
        pct = val / total * 100.0
        col = color_for(name, args.palette)
        esc_name = html.escape(name, quote=True)
        chars = int(w / 6.2)
        label = "" if chars < 3 else (name if len(name) <= chars else name[:max(0, chars - 2)] + "..")
        rid = ' id="root"' if d == 0 else ""
        a('<g class="f"{} data-x="{:.3f}" data-w="{:.3f}" data-d="{}" data-v="{}" '
          'data-name="{}" data-color="{}" onclick="zoom(this)" '
          'onmouseover="show(evt,\'{}\',{},\'{:.2f}\')" onmouseout="clear()">'
          .format(rid, x, w, d, val, esc_name, col, esc_name, val, pct))
        a('<title>{} — {} {} ({:.2f}%)</title>'.format(esc_name, val, args.countname, pct))
        a('<rect x="{:.3f}" y="{}" width="{:.3f}" height="{}" fill="{}" rx="1"/>'
          .format(PAD + x, y, max(w, 0.1), FH - 1, col))
        if label:
            a('<text x="{:.3f}" y="{}">{}</text>'.format(PAD + x + 3, y + FH - 5, html.escape(label)))
        a('</g>')

    a('<text x="{}" y="{}" style="font-size:10px;fill:#888">{}</text>'.format(
        PAD, H - 20, html.escape(order_note)))
    a('</svg>')
    return "\n".join(out)


# --------------------------------------------------------------------------


def main():
    p = argparse.ArgumentParser(add_help=True, description="folded stacks -> SVG flamegraph")
    p.add_argument("files", nargs="*", help="folded stack files (default: stdin)")
    p.add_argument("--fold-perf", action="store_true", help="input is raw `perf script` output")
    p.add_argument("--title", default="Flame Graph")
    p.add_argument("--subtitle", default="")
    p.add_argument("--width", type=int, default=1400)
    p.add_argument("--height", type=int, default=16)
    p.add_argument("--minwidth", type=float, default=0.1)
    p.add_argument("--inverted", action="store_true")
    p.add_argument("--reverse", action="store_true", help="alias for --inverted")
    p.add_argument("--focus", default="")
    p.add_argument("--prune", default="")
    p.add_argument("--palette", default="warm", choices=["warm", "cold", "mono"])
    p.add_argument("--countname", default="samples")
    p.add_argument("--top", type=int, default=0, help="print top N self-cost frames to stderr")
    p.add_argument("--fold-out", default="",
                   help="write folded stacks to this path and exit (no SVG)")
    p.add_argument("-o", "--output", default="-")
    args = p.parse_args()
    args.inverted = args.inverted or args.reverse

    if args.files:
        lines = []
        for f in args.files:
            with open(f, "r", errors="replace") as fh:
                lines.extend(fh.readlines())
    else:
        lines = sys.stdin.readlines()

    if args.fold_perf:
        lines = fold_perf_script(lines)

    if args.fold_out:
        folded = defaultdict(int)
        for frames, n in parse_folded(lines):
            folded[";".join(frames)] += n
        with open(args.fold_out, "w") as fh:
            for k, v in sorted(folded.items(), key=lambda kv: -kv[1]):
                fh.write("{} {}\n".format(k, v))
        sys.stderr.write("wrote {} ({} unique stacks)\n".format(args.fold_out, len(folded)))
        return

    stacks = parse_folded(lines)
    if args.focus:
        stacks = [(f, n) for (f, n) in stacks if any(args.focus in x for x in f)]
    if args.prune:
        stacks = [(f, n) for (f, n) in stacks if not any(args.prune in x for x in f)]

    if not stacks:
        sys.stderr.write("flamegraph.py: no stacks parsed. "
                         "Is the input folded stacks? Try --fold-perf for raw `perf script`.\n")
        sys.exit(1)

    total = sum(n for _, n in stacks)
    root = build_tree(stacks, inverted=args.inverted)

    if args.top:
        self_cost = defaultdict(int)
        for frames, n in stacks:
            self_cost[frames[-1]] += n
        sys.stderr.write("\nTop {} frames by self cost (of {} {}):\n".format(
            args.top, total, args.countname))
        for name, n in sorted(self_cost.items(), key=lambda kv: -kv[1])[:args.top]:
            sys.stderr.write("  {:6.2f}%  {:>10}  {}\n".format(n / total * 100, n, name[:110]))
        sys.stderr.write("\n")

    boxes, depth = flatten(root, args.width - 20, args.height, args.minwidth,
                           args.inverted, total)
    note = ("icicle / inverted: merged from the leaf up — use it to find costs spread "
            "across many call sites"
            if args.inverted else
            "flame: merged from the root down — width = share of "
            + args.countname + "; x position is not time")
    if not args.subtitle:
        args.subtitle = "{} {}, {} unique stacks, {} frames drawn".format(
            total, args.countname, len(stacks), len(boxes))
    svg = render(boxes, depth, total, args, note)

    if args.output == "-":
        sys.stdout.write(svg + "\n")
    else:
        with open(args.output, "w") as fh:
            fh.write(svg + "\n")
        sys.stderr.write("wrote {}\n".format(args.output))


if __name__ == "__main__":
    main()