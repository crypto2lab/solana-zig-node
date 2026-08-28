# CPU Analysis Reference

Contents:
1. Event menu — what to count and when
2. Derived metrics and threshold tables
3. Reading a `perf stat` block
4. Sampling: rates, call-graph modes, duration
5. Flamegraph reading guide
6. Differential profiling
7. Off-CPU analysis
8. Lock contention and false sharing
9. Microarchitecture: top-down method
10. SIMD, branch, and memory-access wins
11. Failure modes and fixes

---

## 1. Event menu

Check what your machine actually supports before building a command line: `perf list`, `perf list metric`, `perf list metricgroup`.

**Software events (always available, no PMU needed — the fallback on cloud VMs):**

```
task-clock          wall time the task spent on CPU (ms); the denominator for "% of CPU"
context-switches    scheduler churn
cpu-migrations      thread bouncing across cores (cache-hostile)
page-faults         minor + major
minor-faults        no I/O; first touch of anonymous memory, COW
major-faults        backed by I/O; each one is ~ms-scale
```

**Hardware events (need PMU access):**

```
cycles                     core clock cycles
instructions               retired instructions
branches / branch-misses   control-flow predictability
cache-references / cache-misses    last-level cache, coarse
L1-dcache-loads / L1-dcache-load-misses
LLC-loads / LLC-load-misses / LLC-stores / LLC-store-misses
dTLB-loads / dTLB-load-misses / iTLB-load-misses
stalled-cycles-frontend    fetch/decode starvation
stalled-cycles-backend     execution/memory starvation
```

`perf stat -d` adds one level of detail, `-dd` two, `-ddd` three. Start with `-d`.

**Tracepoints (need `perf_event_paranoid <= -1` or CAP_PERFMON):**

```
sched:sched_switch, sched:sched_wakeup, sched:sched_stat_sleep
syscalls:sys_enter_*, syscalls:sys_exit_*
block:block_rq_issue, block:block_rq_complete
kmem:kmalloc, kmem:mm_page_alloc
```

---

## 2. Derived metrics and thresholds

Compute these from the counter block. The thresholds are heuristics for typical server workloads, not laws — a hand-tuned SIMD kernel and a pointer-chasing index legitimately live at opposite ends.

| Metric | Formula | Reading |
|---|---|---|
| **IPC** | `instructions / cycles` | `> 2.0` very good, mostly compute-bound. `1.0–2.0` healthy. `0.7–1.0` mediocre. `< 0.7` stalled — look at memory and branches, not at instruction count. Modern cores retire up to 4–6 instructions/cycle, so IPC is a *fraction of peak*, not an absolute score. |
| **Branch miss rate** | `branch-misses / branches` | `< 1%` fine. `1–3%` worth a look. `> 5%` a real cost — likely a data-dependent branch in a hot loop; consider branchless/`select`, sorting inputs, or a lookup table. |
| **LLC miss rate** | `cache-misses / cache-references` | `< 10%` fine. `10–30%` memory pressure. `> 30%` memory-bound — layout, prefetch, or working-set problem. |
| **Cache misses per instruction** | `cache-misses / instructions` | More robust than the ratio above (which is sensitive to how many references occur at all). `> 0.01` is a strong memory-bound signal. |
| **Frontend stall %** | `stalled-cycles-frontend / cycles` | `> 20%` suggests instruction-fetch pressure: huge code footprint, aggressive inlining bloat, iTLB misses. Uncommon in numeric code, common in large interpreters and dispatch-heavy code (e.g. a bytecode VM). |
| **Backend stall %** | `stalled-cycles-backend / cycles` | `> 30%` suggests execution stalls — usually waiting on memory, sometimes long-latency ops (div, sqrt) or dependency chains. |
| **Task-clock utilization** | `task-clock / wall-time` | Compare against `threads × wall-time` to see whether parallelism is actually happening. |
| **Migrations per second** | `cpu-migrations / seconds` | High values with poor IPC suggest pinning would help. |

**Caveat on `cache-references`/`cache-misses`:** the exact events these map to vary by vendor and generation. Prefer explicit `LLC-*` and `L1-dcache-*` events when the distinction matters, and note the CPU model in the report.

---

## 3. Reading a `perf stat` block

```bash
perf stat -e task-clock,cycles,instructions,branches,branch-misses,\
cache-references,cache-misses,stalled-cycles-frontend,stalled-cycles-backend \
  -p <pid> -- sleep 30
```

Useful variants:

```bash
perf stat -d -p <pid> -- sleep 30           # detailed, auto event set
perf stat -I 1000 -p <pid>                  # print every 1000 ms — shows phase changes
perf stat -a -A -e cycles,instructions -- sleep 10   # system-wide, per-CPU breakdown
perf stat --per-thread -p <pid> -- sleep 10 # per-thread breakdown; finds the one hot thread
perf stat -r 5 -- ./bench                   # 5 repeats with stddev, for benchmarks
```

`-I 1000` deserves special mention: a workload whose IPC swings between 0.4 and 2.5 across the window is two workloads. Profile them separately.

Read `<not supported>` or `<not counted>` as "no PMU here" (virtualized) or "event multiplexing dropped it" (too many events for available counters). If you see a `[ 45.00% ]` scaling annotation, events were multiplexed and the numbers are extrapolated — reduce the event count for accuracy.

---

## 4. Sampling

```bash
# Frame pointers present (best: cheap, accurate, complete)
perf record -F 99 -g --call-graph fp -p <pid> -- sleep 30

# No frame pointers (heavier, needs .eh_frame/DWARF, may truncate deep stacks)
perf record -F 99 -g --call-graph dwarf,16384 -p <pid> -- sleep 30

# Intel LBR (cheap, hardware-limited depth ~32, needs Intel + permissions)
perf record -F 99 -g --call-graph lbr -p <pid> -- sleep 30

# Whole system, to catch kernel time and other processes
perf record -F 99 -ag -- sleep 30

# Launch and profile a command directly
perf record -F 99 -g --call-graph fp -- ./mybench --workload heavy
```

**Choosing a rate.** `-F 99` avoids beating against 100 Hz timers. Overhead at 99 Hz is typically well under 1%. Raise to `-F 999` when you need resolution below ~1%, and accept both the overhead and the larger file. Lower to `-F 49` for very long captures.

**Choosing a duration.** You need enough samples that the stacks you care about have solid counts. Rough rule: samples ≈ `rate × duration × busy_threads`. To resolve a 1% stack with ~100 samples in it you want ~10,000 total samples — that's 30 s at 99 Hz on ~3 busy threads. Report your sample count; it is the error bar.

**Reading a recording:**

```bash
perf report --stdio --sort overhead,symbol      # flat, by self time
perf report --stdio -g graph,0.5,caller         # call tree, 0.5% threshold
perf report --stdio --no-children               # self time only — often clearer
perf report --stdio --sort dso                  # which library/binary dominates
perf annotate --stdio <symbol>                  # instruction-level, needs symbols
perf script > out.stacks                        # raw, for folding
```

`--children` (default) attributes callee time to callers — good for finding *which subsystem* is expensive. `--no-children` shows self time — good for finding *which function* to optimize. Look at both; disagreement between them is informative (a wide-children/narrow-self function is orchestration, not a hotspot).

**Per-thread and per-CPU:**

```bash
perf record -F 99 -g -t <tid> -- sleep 30       # single thread
perf record -F 99 -g -C 0-3 -- sleep 30         # specific cores
perf top -p <pid>                               # live, for a quick look
perf top -p <pid> -e cache-misses               # live, by a different event
```

---

## 5. Reading a flamegraph

- **X axis is not time.** It is alphabetically sorted stack aggregation. Width = fraction of samples. A wide frame is expensive; its horizontal position means nothing.
- **Read width-first.** The widest plateau near the top is where CPU is actually being consumed. Tall towers are just deep call chains and often cost nothing.
- **Self time vs. total.** A wide frame with a wide single child is a pass-through. The interesting frame is the widest one with *no* wide child — that's where the cycles are.
- **Plateaus of many narrow siblings** mean the cost is spread across call sites — usually an allocator, a lock, a `memcpy`, or a logging path. Invert the graph (`--inverted` in most tools, or fold from the leaf) to see it: `scripts/cpu_profile.sh --inverted`.
- **`[unknown]` frames** mean broken unwinding. Fix the build before interpreting anything.
- **Kernel frames** (typically shown separately, or with `[k]` markers) tell you about syscall cost. A wide `entry_SYSCALL_64` region means you're syscall-bound — batch, or use `io_uring`/`recvmmsg`/`sendmmsg`.
- Ignore anything under ~1% at typical sample counts. It is noise.

---

## 6. Differential profiling

The single most useful technique for regressions.

```bash
# Record both, interleaved: A, B, A, B ...
perf record -F 99 -g -o perf.old.data -- ./bench-old
perf record -F 99 -g -o perf.new.data -- ./bench-new

perf diff perf.old.data perf.new.data
perf diff --sort symbol perf.old.data perf.new.data
```

`perf diff` prints per-symbol delta percentages. Symbols that gained the most are your regression candidates. Beware of inlining differences between builds renaming or merging symbols — a "new" hot symbol is sometimes an old one that stopped being inlined.

For a visual: produce folded stacks for both and render a differential flamegraph, or simply diff the folded files and sort by delta:

```bash
scripts/cpu_profile.sh --fold-only -i perf.old.data -o old.folded
scripts/cpu_profile.sh --fold-only -i perf.new.data -o new.folded
python3 - <<'EOF'
import collections
def load(p):
    d=collections.Counter()
    for line in open(p):
        s,c=line.rsplit(' ',1); d[s]+=int(c)
    return d
a,b=load('old.folded'),load('new.folded')
ta,tb=sum(a.values()),sum(b.values())
delta={k:(b[k]/tb - a[k]/ta)*100 for k in set(a)|set(b)}
for k,v in sorted(delta.items(), key=lambda kv:-abs(kv[1]))[:25]:
    print(f"{v:+7.2f}%  {k[-160:]}")
EOF
```

---

## 7. Off-CPU analysis

On-CPU profiles cannot see waiting. For latency problems, waiting is usually the answer.

**Cheapest first — `/proc`:**

```bash
grep -E 'ctxt_switches' /proc/<pid>/status
# voluntary   = blocked on something (lock, I/O, sleep)
# nonvoluntary = preempted (oversubscription)

for t in /proc/<pid>/task/*; do
  echo "$(basename $t) $(cat $t/comm) $(cat $t/wchan 2>/dev/null)"
done | sort -k3 | uniq -c -f2 | sort -rn | head
```

Sampling `wchan` a handful of times is a poor man's off-CPU profile and often sufficient. A dominant `futex_wait` means lock contention; `poll_schedule_timeout` means an event loop is idle (fine); `io_schedule` means disk.

**Syscall accounting:**

```bash
perf trace -s -p <pid> -- sleep 10       # per-syscall count, errors, total and max latency
strace -c -f -p <pid>                    # fallback; much higher overhead — short windows only
```

The `max` column in `perf trace -s` output is the tail-latency clue: one 200 ms `fsync` explains a p99 that no average will.

**Scheduler-level:**

```bash
perf sched record -- sleep 10
perf sched latency --sort max            # per-task wakeup and run-queue delay
perf sched timehist                      # per-event timeline
```

Requires `CONFIG_SCHEDSTATS` and elevated permissions. `perf sched latency` sorted by max is the direct answer to "which thread is being starved."

**Run-queue pressure:**

```bash
vmstat 1 10          # 'r' column = runnable threads; > cores means oversubscription
cat /proc/pressure/cpu /proc/pressure/memory /proc/pressure/io   # PSI, if available
```

PSI (`/proc/pressure/*`) is underused and excellent: `some avg10` above a few percent for `cpu` or `io` is a direct statement that tasks are stalling on that resource.

---

## 8. Lock contention and false sharing

**The contention triad:** idle cores + low IPC + high `futex` syscall count. Confirm with `perf trace -s` (look for `futex`) and the `voluntary_ctxt_switches` rate.

Narrowing to a specific lock:

```bash
# Sample stacks at futex entry — shows which call sites block
perf record -e syscalls:sys_enter_futex -g -p <pid> -- sleep 10
perf report --stdio -g graph,1

# Where available, contention tracepoints
perf list | grep -i lock
```

Spinlock-style contention hides from `futex` counting entirely: it burns CPU instead. Signature is high CPU, very low IPC, and a hot atomic instruction in `perf annotate`. Look for `lock cmpxchg` / `lock xadd` dominating a hot symbol.

**False sharing** — two threads writing different variables on the same 64-byte cache line — looks like contention but has no lock involved. Signature: high `LLC-store-misses` or high cache-coherence traffic, poor scaling with thread count, no `futex` activity.

```bash
perf c2c record -a -- sleep 10
perf c2c report --stdio     # ranks cache lines by HITM (modified-line sharing)
```

The fix is padding/alignment (`align(64)` on the hot fields, or separating per-thread counters into cache-line-sized slots), not a different lock. In a validator this bites hardest on shared atomic counters and on ring-buffer head/tail indices touched by producer and consumer.

**Scaling test as a cheap substitute:** run the workload at 1, 2, 4, 8 threads and plot throughput. Sub-linear scaling that flattens is contention or a shared resource; *negative* scaling past a point is almost always cache-line ping-pong.

---

## 9. Top-down microarchitecture analysis

When available, the top-down method attributes every pipeline slot to one of four buckets — Retiring, Bad Speculation, Frontend Bound, Backend Bound — which is a much better first question than "which function is hot."

```bash
perf stat --topdown -a -- sleep 10          # Intel, older interface
perf stat -M TopdownL1 -p <pid> -- sleep 10 # metric-group interface
perf list metricgroup                        # discover what this CPU offers
perf stat -M PipelineL1 -p <pid> -- sleep 10 # common on AMD
```

Interpretation:

- **Retiring high** — the machine is doing useful work; the win is algorithmic (do less work) or vectorization (do it in fewer instructions).
- **Bad Speculation high** — branch mispredicts. Restructure branches, sort data, go branchless.
- **Frontend Bound high** — instruction supply. Code bloat, excessive inlining, indirect-call-heavy dispatch. Consider `-Doptimize=ReleaseSmall` for the cold paths, or PGO/BOLT-style layout.
- **Backend Bound high** — usually memory. Drill into L1/L2/LLC/TLB misses and data layout.

Not available on most virtualized cloud instances. When it isn't, the IPC + stall-split heuristics in section 2 are the substitute.

---

## 10. Common CPU wins, ranked by usual payoff

1. **Do less work.** Redundant computation, work done per-item that could be done per-batch, allocations in a loop, logging in a hot path, hash recomputation. Almost always the biggest single win, and usually visible as a surprising call *count*.
2. **Batch syscalls.** `recvmmsg`/`sendmmsg` instead of per-packet `recvmsg`; `io_uring` for high-rate I/O; buffered writes. In a packet-ingest path this alone routinely doubles throughput.
3. **Fix data layout.** Struct-of-arrays over array-of-structs for scanned data; shrink hot structs so more fit per cache line; separate hot and cold fields. Attacks backend-bound directly.
4. **Batch verification / SIMD.** Especially for signature verification and hashing — batch APIs amortize setup and enable wide lanes.
5. **Reduce allocator traffic.** Arenas for phase-scoped work, pools for fixed-size churn, stack/fixed buffers for small transients.
6. **Fix contention.** Sharded counters, per-thread accumulators merged at the end, lock-free ring buffers, RCU-style read-mostly structures, padding against false sharing.
7. **Improve branch behavior.** Branchless selects, sorted inputs, lookup tables, `@branchHint`/`unlikely` annotations on error paths.
8. **Pin threads.** Reduces migrations and preserves cache locality; matters most for the tightest-budget stages.

Estimate the ceiling before doing any of these. If the target is 8% of a 60%-CPU-bound process, the best possible outcome is ~5% wall-clock.

---

## 11. Failure modes and fixes

| Symptom | Cause | Fix |
|---|---|---|
| `perf: Permission denied` | `perf_event_paranoid` too high | `sudo sysctl -w kernel.perf_event_paranoid=1` |
| `<not supported>` for `cycles` | No PMU (virtualized) | Use software events; say so in the report |
| Flat one-frame stacks | No frame pointers | Rebuild with frame pointers, or use `--call-graph dwarf` |
| Hex addresses instead of names | Stripped binary / missing symbols | Rebuild unstripped; keep a matching binary alongside `perf.data` |
| Truncated deep stacks with dwarf | Stack dump size too small | `--call-graph dwarf,32768` (larger files) |
| `perf.data` gigabytes in size | Rate too high or dwarf mode | Lower `-F`, shorten window, prefer `fp` |
| Symbols wrong after redeploy | Binary changed under `perf.data` | Use `perf archive`, or report from the same machine/build |
| Kernel symbols show as addresses | `kptr_restrict` | `sudo sysctl -w kernel.kptr_restrict=0` |
| Profile looks nothing like production | Debug build, or unrepresentative workload | Rebuild optimized; reproduce the real workload |