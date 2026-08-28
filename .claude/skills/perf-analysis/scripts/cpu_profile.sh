#!/usr/bin/env bash
# cpu_profile.sh — record a CPU profile and produce folded stacks + a flamegraph.
#
# Usage:
#   cpu_profile.sh -p <pid> [-d 30] [-f 99] [-o outdir] [--dwarf] [--inverted]
#   cpu_profile.sh -n <name> [...]
#   cpu_profile.sh -- ./mybinary --args        # launch and profile
#   cpu_profile.sh --fold-only -i perf.data -o out.folded
#   cpu_profile.sh -e cache-misses -p <pid>    # profile a different event
#
# Options:
#   -p PID          profile an existing process
#   -n NAME         resolve PID by process name (first match)
#   -t TID          profile a single thread
#   -C CPUS         profile specific CPUs (e.g. 0-3)
#   -a              system-wide
#   -d SECONDS      duration (default 30)
#   -f HZ           sample rate (default 99)
#   -e EVENT        perf event (default cpu-clock/cycles)
#   -o DIR          output directory (default ./perf-<timestamp>)
#   --dwarf         use DWARF unwinding instead of frame pointers
#   --lbr           use Intel LBR unwinding
#   --inverted      also render an icicle (leaf-merged) graph
#   --no-svg        stop after folding
#   --fold-only     just fold an existing perf.data (-i) into folded stacks
#   --top N         print top N self-cost frames (default 20)
#
# Produces in the output directory:
#   perf.data, perf.folded, report.txt, flame.svg [, icicle.svg]

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

DUR=30; FREQ=99; EVENT=""; OUTDIR=""; TARGET=(); MODE="fp"
INVERTED=0; NOSVG=0; FOLDONLY=0; INDATA=""; TOPN=20; SYSWIDE=0
TITLE=""

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

while [ $# -gt 0 ]; do
  case "$1" in
    -p) TARGET=(-p "$2"); TITLE="pid $2"; shift 2 ;;
    -n) _pid="$(pgrep -f "$2" | head -1)"
        [ -n "$_pid" ] || { echo "no process matching '$2'" >&2; exit 1; }
        TARGET=(-p "$_pid"); TITLE="$2 (pid $_pid)"; shift 2 ;;
    -t) TARGET=(-t "$2"); TITLE="tid $2"; shift 2 ;;
    -C) TARGET=(-C "$2"); TITLE="cpus $2"; shift 2 ;;
    -a) SYSWIDE=1; TITLE="system-wide"; shift ;;
    -d) DUR="$2"; shift 2 ;;
    -f) FREQ="$2"; shift 2 ;;
    -e) EVENT="$2"; shift 2 ;;
    -o) OUTDIR="$2"; shift 2 ;;
    -i) INDATA="$2"; shift 2 ;;
    --dwarf) MODE="dwarf"; shift ;;
    --lbr) MODE="lbr"; shift ;;
    --inverted) INVERTED=1; shift ;;
    --no-svg) NOSVG=1; shift ;;
    --fold-only) FOLDONLY=1; shift ;;
    --top) TOPN="$2"; shift 2 ;;
    -h|--help) usage ;;
    --) shift; CMD=("$@"); TITLE="${CMD[*]}"; break ;;
    *) echo "unknown option: $1" >&2; usage ;;
  esac
done

have perf || { echo "perf not found. See scripts/env_check.sh for install hints." >&2; exit 1; }

: "${OUTDIR:=./perf-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$OUTDIR"

fold() {  # $1 = perf.data path, $2 = output folded path
  local data="$1" out="$2"
  if have stackcollapse-perf.pl; then
    perf script -i "$data" 2>/dev/null | stackcollapse-perf.pl > "$out"
  else
    perf script -i "$data" 2>/dev/null \
      | python3 "$SCRIPT_DIR/flamegraph.py" --fold-perf --fold-out "$out"
  fi
}

if [ "$FOLDONLY" = "1" ]; then
  [ -n "$INDATA" ] || { echo "--fold-only needs -i <perf.data>" >&2; exit 1; }
  fold "$INDATA" "${OUTDIR%/}/perf.folded"
  echo "wrote ${OUTDIR%/}/perf.folded"
  exit 0
fi

# ---- build the record command ----
CG_ARG=()
case "$MODE" in
  fp)    CG_ARG=(--call-graph fp) ;;
  dwarf) CG_ARG=(--call-graph dwarf,16384) ;;
  lbr)   CG_ARG=(--call-graph lbr) ;;
esac
EV_ARG=()
[ -n "$EVENT" ] && EV_ARG=(-e "$EVENT")

REC=(perf record -F "$FREQ" -g "${CG_ARG[@]}" "${EV_ARG[@]}" -o "$OUTDIR/perf.data")
[ "$SYSWIDE" = "1" ] && REC+=(-a)
[ ${#TARGET[@]} -gt 0 ] && REC+=("${TARGET[@]}")

echo "== recording (${DUR}s @ ${FREQ}Hz, call-graph ${MODE})"
if [ "${CMD+x}" = "x" ]; then
  "${REC[@]}" -- "${CMD[@]}"
else
  "${REC[@]}" -- sleep "$DUR"
fi
RC=$?
if [ $RC -ne 0 ] || [ ! -s "$OUTDIR/perf.data" ]; then
  echo "perf record failed (exit $RC). Run scripts/env_check.sh — this is usually" >&2
  echo "perf_event_paranoid, a container seccomp policy, or a missing PMU." >&2
  exit 1
fi

echo "== reports"
perf report -i "$OUTDIR/perf.data" --stdio --no-children --sort overhead,symbol 2>/dev/null \
  > "$OUTDIR/report-self.txt" || true
perf report -i "$OUTDIR/perf.data" --stdio -g graph,0.5,caller 2>/dev/null \
  > "$OUTDIR/report-tree.txt" || true
perf report -i "$OUTDIR/perf.data" --stdio --sort dso 2>/dev/null \
  > "$OUTDIR/report-dso.txt" || true

echo "== folding"
fold "$OUTDIR/perf.data" "$OUTDIR/perf.folded"
NSTACK=$(wc -l < "$OUTDIR/perf.folded")
NSAMP=$(awk '{s+=$NF} END{print s+0}' "$OUTDIR/perf.folded")
echo "   $NSAMP samples in $NSTACK unique stacks"

# Sanity checks that save an hour of misinterpretation.
UNK=$(awk -F';' '{for(i=1;i<=NF;i++) if ($i ~ /^\[unknown/) {c++; break}} END{print c+0}' "$OUTDIR/perf.folded")
DEPTH1=$(awk -F';' '{n=split($0,a,";"); if (n<=2) c++} END{print c+0}' "$OUTDIR/perf.folded")
if [ "$NSTACK" -gt 0 ]; then
  awk -v u="$UNK" -v d="$DEPTH1" -v n="$NSTACK" 'BEGIN{
    if (u*100/n > 20) print "   WARNING: "int(u*100/n)"% of stacks contain [unknown] frames — symbols are missing.";
    if (d*100/n > 50) print "   WARNING: "int(d*100/n)"% of stacks are 1-2 frames deep — frame pointers are likely missing.\n            Rebuild with frame pointers, or re-run with --dwarf.";
  }'
fi
if [ "$NSAMP" -lt 1000 ]; then
  echo "   NOTE: only $NSAMP samples — fine for stacks above ~5%, too few to trust anything smaller."
  echo "         Increase -d or -f for finer resolution."
fi

if [ "$NOSVG" = "1" ]; then exit 0; fi

echo "== rendering"
SUB="${NSAMP} samples, ${DUR}s @ ${FREQ}Hz, call-graph ${MODE}"
python3 "$SCRIPT_DIR/flamegraph.py" \
  --title "CPU flame graph — ${TITLE:-profile}" \
  --subtitle "$SUB" --top "$TOPN" \
  -o "$OUTDIR/flame.svg" < "$OUTDIR/perf.folded"

if [ "$INVERTED" = "1" ]; then
  python3 "$SCRIPT_DIR/flamegraph.py" --inverted \
    --title "Icicle (leaf-merged) — ${TITLE:-profile}" \
    --subtitle "$SUB — costs spread across many call sites show up here" \
    -o "$OUTDIR/icicle.svg" < "$OUTDIR/perf.folded"
fi

echo
echo "output in $OUTDIR:"
ls -1 "$OUTDIR" | sed 's/^/  /'
echo
echo "Read flame.svg width-first. The widest frame with no wide child is where the"
echo "cycles are. Ignore anything under ~1%. Keep this binary around — rebuilding it"
echo "invalidates the symbols in perf.data."