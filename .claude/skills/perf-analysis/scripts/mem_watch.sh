#!/usr/bin/env bash
# mem_watch.sh — sample a process's memory accounting into CSV over time.
# The output is what distinguishes a leak from growth from fragmentation.
#
# Usage:
#   mem_watch.sh <pid> [interval_seconds] [samples]     > mem.csv
#   mem_watch.sh -n <name> [interval_seconds] [samples] > mem.csv
#
# Defaults: interval 5s, samples 720 (= 1 hour).
# Pass samples=0 to run until the process exits or you interrupt it.
#
# Columns:
#   ts_epoch, ts_iso, elapsed_s,
#   vm_rss_kb, vm_hwm_kb, vm_size_kb, vm_swap_kb,
#   rss_anon_kb, rss_file_kb, rss_shmem_kb,
#   pss_kb, private_dirty_kb, anon_hugepages_kb,
#   minflt_per_s, majflt_per_s, threads, num_fds, cg_current_kb
#
# Analysis afterwards:
#   scripts/mem_watch.sh <pid> 5 720 > mem.csv
#   awk -F, 'NR>1{print $3, $4}' mem.csv        # elapsed vs RSS, for a quick plot
#   scripts/mem_watch.sh --summary mem.csv      # slope + verdict

set -uo pipefail

# ---------- summary mode ----------
if [ "${1:-}" = "--summary" ]; then
  CSV="${2:?usage: mem_watch.sh --summary <file.csv>}"
  awk -F, 'NR>1 {
      n++; x=$3; y=$4;
      sx+=x; sy+=y; sxx+=x*x; sxy+=x*y;
      if (n==1 || y<miny) miny=y;
      if (n==1 || y>maxy) maxy=y;
      if (n==1) firsty=y; lasty=y; lastx=x;
      # second half slope for plateau detection
      xs[n]=x; ys[n]=y;
    }
    END {
      if (n < 3) { print "not enough samples"; exit 1 }
      slope = (n*sxy - sx*sy) / (n*sxx - sx*sx);       # kB per second
      printf "samples          %d over %.0f s\n", n, lastx;
      printf "RSS first/last   %.1f / %.1f MiB\n", firsty/1024, lasty/1024;
      printf "RSS min/max      %.1f / %.1f MiB\n", miny/1024, maxy/1024;
      printf "overall slope    %+.3f MiB/hour\n", slope*3600/1024;
      h = int(n/2);
      sx2=sy2=sxx2=sxy2=0; m=0;
      for (i=h; i<=n; i++) { m++; sx2+=xs[i]; sy2+=ys[i]; sxx2+=xs[i]*xs[i]; sxy2+=xs[i]*ys[i] }
      slope2 = (m*sxy2 - sx2*sy2) / (m*sxx2 - sx2*sx2);
      printf "2nd-half slope   %+.3f MiB/hour\n", slope2*3600/1024;
      print "";
      if (slope*3600/1024 < 1 && slope*3600/1024 > -1) {
        print "VERDICT: flat. No growth over this window."
      } else if (slope2 < slope*0.3) {
        print "VERDICT: growth that is flattening -> looks like bounded GROWTH (caches/indexes",
              "filling), not a leak. Identify what sets the plateau."
      } else {
        printf "VERDICT: sustained growth at %+.1f MiB/hour and not flattening -> LEAK or\n", slope*3600/1024;
        print "         unbounded retention. Compare against application-level live bytes:",
              "if the allocator says flat, it is fragmentation/retention, not a leak."
      }
    }' "$CSV"
  exit 0
fi

# ---------- sampling mode ----------
usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

PID=""
case "${1:-}" in
  -h|--help|"") usage ;;
  -n) shift; [ $# -ge 1 ] || usage
      PID="$(pgrep -f "$1" | head -1)"
      [ -n "$PID" ] || { echo "no process matching '$1'" >&2; exit 1; }
      shift ;;
  *) PID="$1"; shift ;;
esac
INTERVAL="${1:-5}"; [ $# -ge 1 ] && shift
SAMPLES="${1:-720}"

[ -d "/proc/$PID" ] || { echo "no such pid: $PID" >&2; exit 1; }

CLK="$(getconf CLK_TCK 2>/dev/null || echo 100)"
sfield() { awk -v k="$1" '$1==k":"{print $2; exit}' "/proc/$PID/status" 2>/dev/null; }
rfield() { awk -v k="$1" '$1==k":"{print $2; exit}' "/proc/$PID/smaps_rollup" 2>/dev/null; }

echo "ts_epoch,ts_iso,elapsed_s,vm_rss_kb,vm_hwm_kb,vm_size_kb,vm_swap_kb,rss_anon_kb,rss_file_kb,rss_shmem_kb,pss_kb,private_dirty_kb,anon_hugepages_kb,minflt_per_s,majflt_per_s,threads,num_fds,cg_current_kb"

START=$(date +%s)
PREV_MIN=""; PREV_MAJ=""; PREV_T=""
i=0
while :; do
  [ -d "/proc/$PID" ] || { echo "# process $PID exited" >&2; break; }
  NOW=$(date +%s)
  ELAPSED=$(( NOW - START ))

  MIN=$(awk '{print $10}' "/proc/$PID/stat" 2>/dev/null)
  MAJ=$(awk '{print $12}' "/proc/$PID/stat" 2>/dev/null)
  if [ -n "$PREV_MIN" ] && [ -n "$PREV_T" ] && [ "$NOW" -gt "$PREV_T" ]; then
    DT=$(( NOW - PREV_T ))
    MINR=$(awk -v a="$PREV_MIN" -v b="${MIN:-0}" -v d="$DT" 'BEGIN{printf "%.0f", (b-a)/d}')
    MAJR=$(awk -v a="$PREV_MAJ" -v b="${MAJ:-0}" -v d="$DT" 'BEGIN{printf "%.0f", (b-a)/d}')
  else
    MINR=""; MAJR=""
  fi
  PREV_MIN="${MIN:-0}"; PREV_MAJ="${MAJ:-0}"; PREV_T="$NOW"

  CG=""
  if [ -r "/sys/fs/cgroup/memory.current" ]; then
    CG=$(( $(cat /sys/fs/cgroup/memory.current 2>/dev/null || echo 0) / 1024 ))
  fi
  NFD=$(ls "/proc/$PID/fd" 2>/dev/null | wc -l)

  printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
    "$NOW" "$(date -Is)" "$ELAPSED" \
    "$(sfield VmRSS)" "$(sfield VmHWM)" "$(sfield VmSize)" "$(sfield VmSwap)" \
    "$(sfield RssAnon)" "$(sfield RssFile)" "$(sfield RssShmem)" \
    "$(rfield Pss)" "$(rfield Private_Dirty)" "$(rfield AnonHugePages)" \
    "$MINR" "$MAJR" "$(sfield Threads)" "$NFD" "$CG"

  i=$(( i + 1 ))
  [ "$SAMPLES" -ne 0 ] && [ "$i" -ge "$SAMPLES" ] && break
  sleep "$INTERVAL"
done