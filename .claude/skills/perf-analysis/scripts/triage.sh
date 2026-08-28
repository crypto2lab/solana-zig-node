#!/usr/bin/env bash
# triage.sh — Phase-2 snapshot. One pass over a live process: per-thread CPU,
# memory accounting, fault and context-switch rates, syscall-ish signals, and a
# perf stat counter block with derived IPC.
#
# Usage:
#   triage.sh <pid> [duration_seconds]
#   triage.sh -n <process-name> [duration_seconds]
#
# Default duration 15s. Everything degrades gracefully if perf is unavailable.

set -uo pipefail

DUR=15
PID=""

usage() { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

case "${1:-}" in
  -h|--help|"") usage ;;
  -n) shift; [ $# -ge 1 ] || usage
      PID="$(pgrep -f "$1" | head -1)"
      [ -n "$PID" ] || { echo "no process matching '$1'" >&2; exit 1; }
      shift ;;
  *)  PID="$1"; shift ;;
esac
[ $# -ge 1 ] && DUR="$1"

[ -d "/proc/$PID" ] || { echo "no such pid: $PID" >&2; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }
hdr() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
statfield() { awk -v n="$2" '{print $n}' "/proc/$1/stat" 2>/dev/null; }
sfield() { awk -v k="$2" '$1==k":"{print $2}' "/proc/$1/status" 2>/dev/null; }

CMD="$(tr '\0' ' ' < "/proc/$PID/cmdline" 2>/dev/null | cut -c1-160)"
NCPU="$(nproc 2>/dev/null || echo 1)"
CLK="$(getconf CLK_TCK 2>/dev/null || echo 100)"

printf '\033[1mTRIAGE\033[0m pid=%s  window=%ss  cores=%s  %s\n' "$PID" "$DUR" "$NCPU" "$(date -Is)"
printf 'cmd: %s\n' "$CMD"

# ---------- take T0 snapshot ----------
T0_UTIME=$(statfield "$PID" 14); T0_STIME=$(statfield "$PID" 15)
T0_MINFLT=$(statfield "$PID" 10); T0_MAJFLT=$(statfield "$PID" 12)
T0_VCS=$(sfield "$PID" voluntary_ctxt_switches)
T0_NVCS=$(sfield "$PID" nonvoluntary_ctxt_switches)
T0_RSS=$(sfield "$PID" VmRSS)
declare -A T0_THREAD
for t in /proc/"$PID"/task/*; do
  tid="${t##*/}"
  u=$(awk '{print $14}' "$t/stat" 2>/dev/null); s=$(awk '{print $15}' "$t/stat" 2>/dev/null)
  [ -n "${u:-}" ] && T0_THREAD[$tid]=$(( u + s ))
done
T0_EPOCH=$(date +%s.%N)

# ---------- perf stat over the window (runs concurrently) ----------
PERF_OUT="$(mktemp)"
PERF_PID=""
if have perf; then
  perf stat -e task-clock,cycles,instructions,branches,branch-misses,\
cache-references,cache-misses,stalled-cycles-frontend,stalled-cycles-backend,\
context-switches,cpu-migrations,page-faults,minor-faults,major-faults \
    -p "$PID" -- sleep "$DUR" >"$PERF_OUT" 2>&1 &
  PERF_PID=$!
fi

if [ -n "$PERF_PID" ]; then wait "$PERF_PID" 2>/dev/null; else sleep "$DUR"; fi

# ---------- take T1 snapshot ----------
T1_EPOCH=$(date +%s.%N)
ELAPSED=$(awk -v a="$T0_EPOCH" -v b="$T1_EPOCH" 'BEGIN{printf "%.3f", b-a}')
[ -d "/proc/$PID" ] || { echo "process exited during the window"; exit 1; }

T1_UTIME=$(statfield "$PID" 14); T1_STIME=$(statfield "$PID" 15)
T1_MINFLT=$(statfield "$PID" 10); T1_MAJFLT=$(statfield "$PID" 12)
T1_VCS=$(sfield "$PID" voluntary_ctxt_switches)
T1_NVCS=$(sfield "$PID" nonvoluntary_ctxt_switches)

D_UTIME=$(( T1_UTIME - T0_UTIME )); D_STIME=$(( T1_STIME - T0_STIME ))
CPU_PCT=$(awk -v u="$D_UTIME" -v s="$D_STIME" -v c="$CLK" -v e="$ELAPSED" \
  'BEGIN{printf "%.1f", (u+s)/c/e*100}')
USR_PCT=$(awk -v u="$D_UTIME" -v c="$CLK" -v e="$ELAPSED" 'BEGIN{printf "%.1f", u/c/e*100}')
SYS_PCT=$(awk -v s="$D_STIME" -v c="$CLK" -v e="$ELAPSED" 'BEGIN{printf "%.1f", s/c/e*100}')
CORES_USED=$(awk -v p="$CPU_PCT" 'BEGIN{printf "%.2f", p/100}')
SAT=$(awk -v p="$CPU_PCT" -v n="$NCPU" 'BEGIN{printf "%.0f", p/n}')

hdr "CPU utilization"
printf '  total          %s%% of one core  (%s cores worth of %s available, %s%% of machine)\n' \
  "$CPU_PCT" "$CORES_USED" "$NCPU" "$SAT"
printf '  user / system  %s%% / %s%%   %s\n' "$USR_PCT" "$SYS_PCT" \
  "$(awk -v u="$USR_PCT" -v s="$SYS_PCT" 'BEGIN{if (s>u) print "<-- system-dominated: look at syscalls/IO"; else print ""}')"

hdr "Per-thread CPU (top 20 by CPU in window)"
THREADTMP="$(mktemp)"
for t in /proc/"$PID"/task/*; do
  tid="${t##*/}"
  u=$(awk '{print $14}' "$t/stat" 2>/dev/null); s=$(awk '{print $15}' "$t/stat" 2>/dev/null)
  [ -z "${u:-}" ] && continue
  now=$(( u + s )); before=${T0_THREAD[$tid]:-$now}
  pct=$(awk -v d=$(( now - before )) -v c="$CLK" -v e="$ELAPSED" 'BEGIN{printf "%.1f", d/c/e*100}')
  name=$(cat "$t/comm" 2>/dev/null)
  wch=$(cat "$t/wchan" 2>/dev/null)
  case "${wch:-}" in ""|0) wch="[running]" ;; esac
  printf '%s\t%s\t%s\t%s\n' "$pct" "$tid" "$name" "$wch" >> "$THREADTMP"
done
sort -rn "$THREADTMP" | head -20 | while IFS=$'\t' read -r pct tid name wch; do
  bars=$(awk -v p="$pct" 'BEGIN{n=int(p/5); if(n>20)n=20; s=""; for(i=0;i<n;i++)s=s"#"; print s}')
  printf '  %-8s %-18s %7s%%  %-21s %s\n' "$tid" "$name" "$pct" "$bars" "$wch"
done
MAXTHREAD=$(sort -rn "$THREADTMP" | head -1 | cut -f1)
BUSY_THREADS=$(awk -F'\t' '$1 > 50 {c++} END{print c+0}' "$THREADTMP")
rm -f "$THREADTMP"

THREADS=$(sfield "$PID" Threads)
printf '  threads: %s   busy(>50%%): %s   hottest thread: %s%%\n' "$THREADS" "$BUSY_THREADS" "$MAXTHREAD"
awk -v n="$THREADS" -v b="$BUSY_THREADS" -v m="$MAXTHREAD" 'BEGIN{
  if (n > 2 && b <= 1 && m > 80)
    print "  NOTE: one thread saturated while "n-1" others idle — this is a serialization\n        bottleneck. A whole-process flamegraph will hide it; profile that TID directly\n        (cpu_profile.sh -t <tid>).";
}'

hdr "Context switches (rate over window)"
VCS_R=$(awk -v d=$(( T1_VCS - T0_VCS )) -v e="$ELAPSED" 'BEGIN{printf "%.0f", d/e}')
NVCS_R=$(awk -v d=$(( T1_NVCS - T0_NVCS )) -v e="$ELAPSED" 'BEGIN{printf "%.0f", d/e}')
printf '  voluntary      %s/s   (blocking: locks, IO, sleeps)\n' "$VCS_R"
printf '  nonvoluntary   %s/s   (preemption: oversubscription)\n' "$NVCS_R"
awk -v v="$VCS_R" -v nv="$NVCS_R" 'BEGIN{
  if (v > 10000) print "  NOTE: high voluntary rate — go to Phase 3C (off-CPU / contention).";
  if (nv > v && nv > 1000) print "  NOTE: preemption-dominated — count runnable threads vs cores (vmstat 1)."
}'

hdr "Memory"
for k in VmRSS VmHWM VmSize VmSwap RssAnon RssFile RssShmem; do
  v=$(sfield "$PID" "$k"); [ -n "${v:-}" ] && printf '  %-14s %10s kB\n' "$k" "$v"
done
if [ -r "/proc/$PID/smaps_rollup" ]; then
  awk '/^(Pss|Private_Dirty|Private_Clean|Shared_Dirty|Shared_Clean|AnonHugePages|Swap):/ \
       {printf "  %-14s %10s kB\n", substr($1,1,length($1)-1), $2}' "/proc/$PID/smaps_rollup"
fi
RSS_NOW=$(sfield "$PID" VmRSS)
if [ -n "${T0_RSS:-}" ] && [ -n "${RSS_NOW:-}" ]; then
  awk -v a="$T0_RSS" -v b="$RSS_NOW" -v e="$ELAPSED" 'BEGIN{
    d=b-a; if (e>0) printf "  RSS delta  %+d kB over %.1fs  (%+.1f MB/hour if sustained)\n", d, e, d/1024*3600/e
  }'
fi
MINFLT_R=$(awk -v d=$(( T1_MINFLT - T0_MINFLT )) -v e="$ELAPSED" 'BEGIN{printf "%.0f", d/e}')
MAJFLT_R=$(awk -v d=$(( T1_MAJFLT - T0_MAJFLT )) -v e="$ELAPSED" 'BEGIN{printf "%.0f", d/e}')
printf '  minor faults   %s/s\n' "$MINFLT_R"
printf '  major faults   %s/s   %s\n' "$MAJFLT_R" \
  "$(awk -v m="$MAJFLT_R" 'BEGIN{if (m>0) print "<-- swapping or file IO: latency data from this window is contaminated"}')"
awk -v m="$MINFLT_R" 'BEGIN{if (m>100000) print "  NOTE: very high minor-fault rate — alloc/free churn returning pages to the OS."}'

hdr "Blocking snapshot (wchan across threads)"
for t in /proc/"$PID"/task/*; do cat "$t/wchan" 2>/dev/null; echo; done \
  | sed -e 's/^$/[running]/' -e 's/^0$/[running]/' \
  | sort | uniq -c | sort -rn | head -10 | sed 's/^/  /'
printf '  (futex_* dominating = lock contention; io_schedule = disk;\n'
printf '   poll/epoll/nanosleep = idle waiting, usually fine)\n'

hdr "System context"
if [ -r /proc/pressure/cpu ]; then
  printf '  PSI cpu     %s\n' "$(head -1 /proc/pressure/cpu)"
  printf '  PSI memory  %s\n' "$(head -1 /proc/pressure/memory)"
  printf '  PSI io      %s\n' "$(head -1 /proc/pressure/io)"
fi
printf '  loadavg     %s (machine has %s cores)\n' "$(cut -d' ' -f1-3 /proc/loadavg)" "$NCPU"
awk '/MemAvailable|SwapFree/{printf "  %-12s %s kB\n", substr($1,1,length($1)-1), $2}' /proc/meminfo

hdr "perf stat counters"
if [ -s "$PERF_OUT" ]; then
  sed 's/^/  /' "$PERF_OUT"
  CYC=$(grep -oP '^\s*[\d,\.]+(?=\s+cycles)' "$PERF_OUT" | tr -d ' ,.' | head -1)
  INS=$(grep -oP '^\s*[\d,\.]+(?=\s+instructions)' "$PERF_OUT" | tr -d ' ,.' | head -1)
  BR=$(grep -oP '^\s*[\d,\.]+(?=\s+branches)' "$PERF_OUT" | tr -d ' ,.' | head -1)
  BRM=$(grep -oP '^\s*[\d,\.]+(?=\s+branch-misses)' "$PERF_OUT" | tr -d ' ,.' | head -1)
  CR=$(grep -oP '^\s*[\d,\.]+(?=\s+cache-references)' "$PERF_OUT" | tr -d ' ,.' | head -1)
  CM=$(grep -oP '^\s*[\d,\.]+(?=\s+cache-misses)' "$PERF_OUT" | tr -d ' ,.' | head -1)
  echo
  if [ -n "${CYC:-}" ] && [ -n "${INS:-}" ] && [ "${CYC:-0}" -gt 0 ] 2>/dev/null; then
    IPC=$(awk -v i="$INS" -v c="$CYC" 'BEGIN{printf "%.2f", i/c}')
    printf '  \033[1mIPC = %s\033[0m  ' "$IPC"
    awk -v ipc="$IPC" 'BEGIN{
      if (ipc >= 2.0) print "(very good — compute-bound; win is algorithmic or SIMD)";
      else if (ipc >= 1.5) print "(good — compute-bound)";
      else if (ipc >= 1.0) print "(healthy)";
      else if (ipc >= 0.7) print "(mediocre — check cache/branch below)";
      else print "(STALLED — memory hierarchy or branches, not instruction count)"
    }'
  fi
  [ -n "${BR:-}" ] && [ -n "${BRM:-}" ] && [ "${BR:-0}" -gt 0 ] 2>/dev/null && \
    awk -v b="$BR" -v m="$BRM" 'BEGIN{r=m/b*100; printf "  branch miss rate = %.2f%%  %s\n", r,
      (r>5 ? "(high — data-dependent branch in a hot loop?)" : (r>1 ? "(worth a look)" : "(fine)"))}'
  [ -n "${CR:-}" ] && [ -n "${CM:-}" ] && [ "${CR:-0}" -gt 0 ] 2>/dev/null && \
    awk -v r="$CR" -v m="$CM" 'BEGIN{p=m/r*100; printf "  LLC miss rate    = %.2f%%  %s\n", p,
      (p>30 ? "(memory-bound — data layout / working set)" : (p>10 ? "(memory pressure)" : "(fine)"))}'
  [ -n "${CM:-}" ] && [ -n "${INS:-}" ] && [ "${INS:-0}" -gt 0 ] 2>/dev/null && \
    awk -v m="$CM" -v i="$INS" 'BEGIN{v=m/i; printf "  misses/instr     = %.4f  %s\n", v,
      (v>0.01 ? "(strong memory-bound signal)" : "")}'
else
  printf '  (perf unavailable — no hardware counters collected)\n'
fi
rm -f "$PERF_OUT"

hdr "Next step"
awk -v cpu="$CPU_PCT" -v n="$NCPU" -v v="$VCS_R" -v maj="$MAJFLT_R" -v m="${MAXTHREAD:-0}" 'BEGIN{
  sat = cpu/n;
  if (maj > 10) {
    print "  Major faults present -> fix IO / memory pressure before interpreting anything";
    print "  else. Latency numbers from this window are contaminated (references/memory.md §7).";
  } else if (sat > 70) {
    print "  CPU-saturated across the machine -> Phase 3A, CPU drill-down:";
    print "    scripts/cpu_profile.sh -p <pid> -d 30 --inverted     (then references/cpu.md)";
  } else if (m > 80) {
    print "  A single thread is saturated while the machine is not -> profile that thread";
    print "  directly and look for the serialization:";
    print "    scripts/cpu_profile.sh -t <tid> -d 30                (then references/cpu.md)";
  } else if (v > 5000) {
    print "  Cores idle but blocking heavily -> Phase 3C, off-CPU analysis:";
    print "    perf trace -s -p <pid> -- sleep 10                   (then references/cpu.md §7)";
  } else {
    print "  Neither clearly CPU-bound nor blocking. Either the workload was not running";
    print "  during this window, or the cost is elsewhere (memory growth, external service).";
    print "  Re-run over the window where the symptom actually occurs, or start a memory";
    print "  time series:  scripts/mem_watch.sh <pid> 5 720 > mem.csv";
  }
}'
printf '\n'