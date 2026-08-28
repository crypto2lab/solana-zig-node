#!/usr/bin/env bash
# env_check.sh — verify the machine can actually be profiled, and capture the
# environment block for a performance report.
#
# Usage: env_check.sh [path-to-binary]
#
# Exits 0 always; read the output. Anything marked FAIL will silently ruin a
# profile if ignored.

set -uo pipefail

BIN="${1:-}"
ok()   { printf '  \033[32mOK\033[0m    %s\n' "$*"; }
warn() { printf '  \033[33mWARN\033[0m  %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m  %s\n' "$*"; }
hdr()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }

have() { command -v "$1" >/dev/null 2>&1; }

hdr "Environment (copy into the report appendix)"
printf '  date          %s\n' "$(date -Is)"
printf '  hostname      %s\n' "$(hostname 2>/dev/null || echo '?')"
printf '  kernel        %s\n' "$(uname -sr)"
printf '  arch          %s\n' "$(uname -m)"
if have lscpu; then
  lscpu | grep -E '^(Model name|Architecture|CPU\(s\)|Thread|Core|Socket|NUMA node\(s\)|CPU max MHz|L3 cache|Flags)' \
        | sed 's/^/  /' | cut -c1-200
else
  grep -m1 'model name' /proc/cpuinfo 2>/dev/null | sed 's/^/  /'
  printf '  cpus          %s\n' "$(nproc 2>/dev/null || echo '?')"
fi
printf '  memory        %s\n' "$(awk '/MemTotal/{printf "%.1f GiB", $2/1048576}' /proc/meminfo 2>/dev/null)"
printf '  mem available %s\n' "$(awk '/MemAvailable/{printf "%.1f GiB", $2/1048576}' /proc/meminfo 2>/dev/null)"
printf '  load          %s\n' "$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null)"

hdr "CPU frequency policy"
GOV="$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo unknown)"
case "$GOV" in
  performance) ok "governor = performance (good for A/B comparisons)" ;;
  unknown)     warn "governor unreadable (virtualized?) — frequency may drift between runs" ;;
  *)           warn "governor = $GOV — frequency scaling will add run-to-run noise.
        Fix: sudo cpupower frequency-set -g performance   (or interleave A/B runs)" ;;
esac
if [ -r /sys/devices/system/cpu/intel_pstate/no_turbo ]; then
  printf '  intel_pstate no_turbo = %s\n' "$(cat /sys/devices/system/cpu/intel_pstate/no_turbo)"
fi

hdr "perf availability and permissions"
if have perf; then
  ok "perf found: $(perf --version 2>&1 | head -1)"
else
  fail "perf not installed.
        Debian/Ubuntu: sudo apt install linux-tools-common linux-tools-\$(uname -r)
        Fedora/RHEL:   sudo dnf install perf
        Arch:          sudo pacman -S perf
        Without perf you can still use /proc sampling (triage.sh, mem_watch.sh)."
fi

PARANOID="$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null || echo missing)"
case "$PARANOID" in
  -1|0) ok "perf_event_paranoid=$PARANOID (system-wide and tracepoints allowed)" ;;
  1)    ok "perf_event_paranoid=1 (user-space sampling of your processes allowed;
        system-wide and most tracepoints are not)" ;;
  2)    warn "perf_event_paranoid=2 — per-process sampling works, system-wide does not.
        Fix: sudo sysctl -w kernel.perf_event_paranoid=1" ;;
  3|4)  fail "perf_event_paranoid=$PARANOID — perf is effectively disabled.
        Fix: sudo sysctl -w kernel.perf_event_paranoid=1" ;;
  missing) fail "/proc/sys/kernel/perf_event_paranoid missing — no perf_events support" ;;
  *)    warn "perf_event_paranoid=$PARANOID (unexpected value)" ;;
esac

KPTR="$(cat /proc/sys/kernel/kptr_restrict 2>/dev/null || echo '?')"
if [ "$KPTR" = "0" ]; then
  ok "kptr_restrict=0 (kernel symbols resolvable)"
else
  warn "kptr_restrict=$KPTR — kernel frames will show as addresses.
        Fix (only if you need kernel symbols): sudo sysctl -w kernel.kptr_restrict=0"
fi

hdr "PMU (hardware counter) access"
if have perf; then
  PMU_OUT="$(perf stat -e cycles,instructions -- sleep 0.05 2>&1 || true)"
  if echo "$PMU_OUT" | grep -q 'not supported'; then
    warn "hardware counters NOT supported (virtualized instance / PMU not exposed).
        You get software events only (task-clock, page-faults, context-switches).
        IPC, cache and stall analysis are unavailable — say so in the report."
  elif echo "$PMU_OUT" | grep -qi 'permission\|not permitted'; then
    fail "permission denied reading counters — see perf_event_paranoid above."
  elif echo "$PMU_OUT" | grep -q 'cycles'; then
    ok "hardware counters available"
    if perf list metricgroup 2>/dev/null | grep -qiE 'topdown'; then
      ok "top-down metric groups available (perf stat -M TopdownL1)"
    else
      warn "no top-down metric groups — use IPC + stall heuristics instead"
    fi
  else
    warn "could not determine PMU availability; raw output:"
    echo "$PMU_OUT" | sed 's/^/        /' | head -8
  fi
else
  warn "skipped (no perf)"
fi

hdr "Container / cgroup limits"
if [ -f /.dockerenv ] || grep -qE 'docker|containerd|kubepods' /proc/1/cgroup 2>/dev/null; then
  warn "running inside a container — perf_event_open is often blocked by seccomp.
        Needed: --cap-add=PERFMON (or SYS_ADMIN) and --security-opt seccomp=unconfined"
else
  ok "not obviously containerized"
fi
for f in /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory.current /sys/fs/cgroup/memory.high; do
  [ -r "$f" ] && printf '  %-34s %s\n' "$(basename "$f")" "$(cat "$f")"
done
if [ -r /sys/fs/cgroup/memory.events ]; then
  printf '  memory.events:\n'; sed 's/^/    /' /sys/fs/cgroup/memory.events
fi

hdr "Memory subsystem settings"
THP="$(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || echo 'unavailable')"
printf '  THP enabled   %s\n' "$THP"
printf '  THP defrag    %s\n' "$(cat /sys/kernel/mm/transparent_hugepage/defrag 2>/dev/null || echo 'unavailable')"
printf '  swappiness    %s\n' "$(cat /proc/sys/vm/swappiness 2>/dev/null || echo '?')"
if have numactl; then
  NODES="$(numactl --hardware 2>/dev/null | awk '/available:/{print $2}')"
  if [ "${NODES:-1}" != "1" ]; then
    warn "NUMA: $NODES nodes — remote-memory effects are in play (see references/memory.md §8)"
  else
    ok "single NUMA node"
  fi
else
  printf '  numactl not installed (fine on single-socket machines)\n'
fi
if [ -r /proc/pressure/cpu ]; then
  printf '  PSI cpu       %s\n' "$(head -1 /proc/pressure/cpu)"
  printf '  PSI memory    %s\n' "$(head -1 /proc/pressure/memory)"
  printf '  PSI io        %s\n' "$(head -1 /proc/pressure/io)"
fi

hdr "Other tooling"
for t in flamegraph.pl stackcollapse-perf.pl valgrind heaptrack bpftrace numastat pidstat iostat gdb addr2line nm readelf python3 zig; do
  if have "$t"; then ok "$t"; else printf '  --    %s (not installed)\n' "$t"; fi
done
printf '  note: scripts/flamegraph.py is bundled, so flamegraph.pl is not required.\n'

if [ -n "$BIN" ]; then
  hdr "Binary check: $BIN"
  if [ ! -f "$BIN" ]; then
    fail "not found"
  else
    REAL="$(readlink -f "$BIN" 2>/dev/null || echo "$BIN")"
    [ "$REAL" != "$BIN" ] && printf '  resolves to  %s\n' "$REAL"
    BIN="$REAL"
    FILEOUT="$(file -b "$BIN" 2>/dev/null || echo '?')"
    printf '  %s\n' "$FILEOUT"
    if echo "$FILEOUT" | grep -q 'not stripped'; then
      ok "symbols present"
    elif echo "$FILEOUT" | grep -q ' stripped'; then
      fail "binary is STRIPPED — profiles will show hex addresses.
        Rebuild without stripping (Zig: .strip = false / -fno-strip)."
    fi
    if have readelf; then
      if readelf -S "$BIN" 2>/dev/null | grep -q '\.debug_info'; then
        ok "DWARF debug info present (--call-graph dwarf usable)"
      else
        warn "no .debug_info — DWARF unwinding unavailable; frame pointers required"
      fi
      if readelf -S "$BIN" 2>/dev/null | grep -q '\.eh_frame'; then
        ok ".eh_frame present"
      fi
    fi
    if have nm; then
      NSYM="$(nm -C "$BIN" 2>/dev/null | wc -l)"
      NDYN="$(nm -D -C "$BIN" 2>/dev/null | wc -l)"
      printf '  symbols       %s static / %s dynamic\n' "$NSYM" "$NDYN"
      if [ "$NSYM" -lt 20 ]; then
        fail "no static symbol table — perf will only resolve exported (dynamic) names.
        Internal and static functions will appear as hex addresses."
      fi
    fi
    if have objdump; then
      # Heuristic frame-pointer check: look for the push rbp / mov rsp,rbp prologue.
      PROLOGUES="$(objdump -d --no-show-raw-insn "$BIN" 2>/dev/null \
        | grep -c -E 'push\s+%rbp' || true)"
      printf '  rbp prologues %s\n' "$PROLOGUES"
      if [ "${PROLOGUES:-0}" -lt 10 ]; then
        warn "very few frame-pointer prologues — '--call-graph fp' will produce flat stacks.
        Rebuild with frame pointers (Zig: .omit_frame_pointer = false)."
      else
        ok "frame pointers appear to be present"
      fi
    fi
  fi
fi

hdr "Summary"
printf '  Re-read any FAIL lines above before collecting data. A profile taken with\n'
printf '  broken symbols, missing frame pointers, or an unrepresentative build is not\n'
printf '  worth interpreting.\n\n'