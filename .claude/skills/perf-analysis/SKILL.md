---
name: perf-analysis
description: Systematic CPU and memory performance analysis for native Linux processes, with first-class support for Zig binaries and Solana validator-node workloads (gossip, TPU/QUIC ingest, sigverify, PoH, replay, accounts DB). Use this skill whenever someone reports that something is slow, laggy, dropping packets, falling behind, missing a latency budget, using too much RAM, leaking memory, or growing RSS; whenever they mention profiling, perf, flamegraphs, hotspots, bottlenecks, IPC, cache misses, allocations, heap growth, GC/allocator pressure, throughput regressions, tail latency, or benchmark comparisons; and whenever they ask for a performance report, a before/after comparison, or "why is this slower than Agave/the old version". Also use it proactively before optimizing anything, so the optimization targets a measured bottleneck rather than a guess.
---

# Performance Analysis: CPU and Memory

Profiling goes wrong in two predictable ways: measuring the wrong thing carefully, or measuring the right thing so sloppily that noise looks like signal. This skill exists to prevent both. It gives you a fixed order of operations — frame the question, verify you *can* measure, triage cheaply, then drill down only along the branch triage picked — and a report format that separates what was measured from what it means.

The single most important habit: **never report a hotspot without reporting what fraction of total time it represents and how confident you are in that number.** "`sha256_hash` is 34% of on-CPU cycles across 3 runs, ±2%" is a finding. "`sha256_hash` looks hot" is a guess wearing a lab coat.

## Bundled resources

Read these when you reach the corresponding phase — don't preload everything.

| File | Read it when |
|---|---|
| `references/cpu.md` | Drilling into CPU: perf event menus, PMU counter formulas, microarchitecture interpretation, off-CPU and lock analysis |
| `references/memory.md` | Drilling into memory: Linux memory accounting, leak vs. growth vs. fragmentation, allocator internals, NUMA/THP |
| `references/zig.md` | The target is a Zig binary: build flags for profilable binaries, allocator instrumentation, leak detection, symbolization quirks |
| `references/solana-node.md` | The target is a validator/blockchain node: subsystem hot-path map, latency budgets, what to instrument per stage |
| `references/report-template.md` | Writing the full report |
| `scripts/` | See "Bundled scripts" below |

## Phase 0 — Frame the question before touching a tool

Spending five minutes here saves an hour of beautiful, useless flamegraphs. Establish, and write down in the report header:

1. **The symptom, quantified.** Not "it's slow" — "p99 slot replay is 610 ms against a 400 ms budget" or "RSS climbs 40 MB/hour and OOMs after ~3 days."
2. **Throughput-bound or latency-bound?** They demand different measurements. Throughput problems are answered by sampling profiles over a steady window. Latency problems are usually answered by *off-CPU* analysis and tail distributions, because the p99 is often waiting, not computing.
3. **The workload that reproduces it.** A profile of an idle node tells you about the idle path. If the symptom only appears under leader-slot load or during snapshot generation, the profile must cover that window.
4. **What "done" looks like.** A target number, or "identify the top 3 contributors." Without this, analysis expands forever.
5. **Regression or steady state?** If something got slower, a differential profile against the known-good build is worth more than any absolute profile. Note the two revisions.

If the user has not given you enough to answer 1–3 and they are present, ask. If they are away, state your assumptions at the top of the report and proceed with the most likely interpretation.

## Phase 1 — Verify you can actually measure

Run `scripts/env_check.sh` first. It reports tool availability, permissions, and the traps below. Do not skip it: half of all failed profiling sessions are a permissions or symbols problem that was diagnosed 20 minutes late.

The things that silently ruin a profile:

- **`perf_event_paranoid`.** `cat /proc/sys/kernel/perf_event_paranoid`. Need `<= 1` for user-space sampling of your own processes, `<= 0` for system-wide, `-1` plus `kernel.kptr_restrict=0` for kernel symbols. Fix: `sudo sysctl -w kernel.perf_event_paranoid=1`.
- **Containers.** `perf_event_open` is commonly blocked by seccomp even when paranoid is permissive. Needs `--cap-add=PERFMON` (or `SYS_ADMIN`) and `--security-opt seccomp=unconfined`. Cloud VMs and most managed Kubernetes disable the PMU entirely — you will get software events (`task-clock`, `page-faults`) but `cycles`/`instructions`/`cache-misses` come back `<not supported>`. Say so in the report rather than reporting zeros.
- **Missing frame pointers.** Without them `--call-graph fp` produces one-frame stacks and a flamegraph that is a flat lawn. See "Build requirements" below.
- **Stripped or missing symbols.** A profile full of hex addresses is a wasted run. Check with `nm -C <binary> | head` or `readelf -S <binary> | grep -E 'symtab|debug'`.
- **Frequency scaling and thermal drift.** Comparing a cold run to a hot one manufactures 15% "regressions." For A/B work, pin the governor (`cpupower frequency-set -g performance`), and always interleave A/B/A/B rather than running all of A then all of B.
- **Wrong PID.** Multi-process supervisors are the usual cause. Confirm with `ps -eLf | grep <name>` and profile the worker, not the parent.

### Build requirements for a profilable binary

You want optimized code with unwind information — release performance, debug visibility. Never profile a debug build and report the results as if they describe production; allocator and bounds-check overhead dominate and the answer will be wrong.

For Zig specifically (flags, `build.zig` snippets, and version differences): read `references/zig.md`. The short version is `-Doptimize=ReleaseFast` (or `ReleaseSafe` when you need the safety checks visible), frame pointers *on*, symbols *not* stripped.

## Phase 2 — Triage (target: under 5 minutes)

Run `scripts/triage.sh <pid|command>`. It captures a short, broad snapshot: per-thread CPU, on-CPU vs. off-CPU split, memory accounting, page-fault rates, context-switch rates, and a `perf stat` counter block. Read the output against this decision tree.

```
Is the process near a CPU core limit?           (%CPU vs. threads × 100)
├── YES, and IPC >= ~1.5           → CPU-bound, compute-heavy.
│                                    Go to Phase 3A. Look for algorithmic waste,
│                                    redundant work, missing batching/SIMD.
├── YES, and IPC <= ~0.7           → CPU-bound, stalled.
│                                    Go to Phase 3A *and* 3B: this is usually
│                                    memory-hierarchy or branch behaviour, not
│                                    "too many instructions".
└── NO — cores are idle while latency is bad
    ├── High voluntary ctxt switches, high off-CPU time
    │                               → Blocking: locks, syscalls, I/O, sleeps.
    │                                 Go to Phase 3C (off-CPU / contention).
    ├── High involuntary ctxt switches
    │                               → Oversubscription or scheduler pressure.
    │                                 Count runnable threads vs. cores first.
    └── RSS or page-fault rate climbing
                                    → Go to Phase 3B (memory).
```

Two cheap questions that resolve a surprising number of cases before any profiling:

- **Is one thread pegged while others idle?** A single saturated thread in a "parallel" pipeline is a serialization bug, and no flamegraph of the whole process will show it clearly. `top -H -p <pid>` or the per-thread table from `triage.sh`.
- **Is the work even necessary?** Check call *counts* before call costs. The most common real-world finding is not a slow function but a function called 100× more than anyone expected.

State the triage verdict explicitly before drilling in. If the user only asked a quick question, the triage verdict plus the top 3 stacks may be the whole answer — don't manufacture a 12-section report for "why is my node using 100% of one core."

## Phase 3A — CPU drill-down

Read `references/cpu.md` for the full event menu and interpretation tables. The workflow:

**1. Counters first, samples second.** `perf stat` is cheap and tells you *which kind* of CPU problem you have. Sampling tells you *where*. Doing it in the other order means you interpret the flamegraph without knowing whether the hot function is hot because it executes a lot of instructions or because it stalls on memory.

```bash
perf stat -e task-clock,cycles,instructions,branches,branch-misses,\
cache-references,cache-misses,stalled-cycles-frontend,stalled-cycles-backend \
  -p <pid> -- sleep 30
```

Derive and report: IPC (`instructions/cycles`), branch miss rate, cache miss rate, and the frontend/backend stall split. `references/cpu.md` has the threshold table and what each pattern implies.

**2. Sample with correct stacks.**

```bash
perf record -F 99 -g --call-graph fp -p <pid> -- sleep 30     # frame pointers present
perf record -F 99 -g --call-graph dwarf,16384 -p <pid> -- sleep 30   # fallback, ~5-10x heavier
```

`-F 99` (not 100) avoids lockstep with periodic timers. 30 s at 99 Hz across N threads is usually enough for stacks above ~1%; go to 300 s or `-F 999` when hunting something in the 0.1% range, and say in the report which you used — sampling error is part of the finding.

**3. Render and read a flamegraph.** `scripts/cpu_profile.sh` handles record → fold → SVG, using the bundled pure-Python renderer so nothing needs to be downloaded. Read it *width-first*: the widest plateau is the answer, the tall spires are usually just deep call chains. Ignore anything under ~1% at typical sample counts.

**4. Differential profiles for regressions.** When comparing two builds, `perf diff` on two `perf.data` files, or diff the folded stack files, beats eyeballing two flamegraphs. Interleave the runs.

**5. Confirm the finding costs what you think.** Before recommending work: estimate the ceiling. "This function is 34% of on-CPU time; eliminating it entirely caps the win at 34% of the CPU-bound portion" is the honest framing, and it frequently kills an optimization that wasn't worth doing.

## Phase 3B — Memory drill-down

Read `references/memory.md`. Memory questions are really three different questions, and conflating them wastes the most time of anything in this skill:

| Question | Signature | Tool of first resort |
|---|---|---|
| **Leak** — memory allocated and never freed | RSS grows monotonically, never plateaus, live allocation count grows without bound | Allocator-level leak detection (Zig `DebugAllocator`/GPA leak check, or a tracking allocator); Valgrind on a `ReleaseSafe`/`Debug` build |
| **Growth** — memory legitimately retained | RSS grows then plateaus at a workload-dependent level; caches/indexes/buffers scale with input | Instrument the data structures; count live entries, not bytes |
| **Fragmentation / retention** — freed but not returned | Heap "in use" is flat while RSS climbs; large gap between allocator accounting and `VmRSS` | `smaps_rollup`, allocator stats, arena/`mmap` threshold tuning |

The core discipline: **always compare an application-level number to a kernel-level number.** Application-level = what the allocator thinks is live. Kernel-level = `VmRSS` / `Pss` from `/proc/<pid>/status` and `/proc/<pid>/smaps_rollup`. Their *ratio over time* distinguishes the three cases above in one chart, and nothing else does it as cleanly.

```bash
scripts/mem_watch.sh <pid> 5 720 > mem.csv     # sample every 5s for 1 hour
```

Then: is `VmRSS` slope positive over the whole window? Does it plateau? Does `RssAnon` grow while `RssFile` is flat (heap) or the reverse (page cache / mmap'd files)? Is `VmHWM` far above current `VmRSS` (a past spike — often the real problem for an OOM report)?

For allocation *rate* rather than footprint — a common cause of CPU cost that shows up as "the allocator is 20% of the profile" — sample allocation call sites:

```bash
perf record -F 99 -g -e page-faults -p <pid> -- sleep 30     # first-touch attribution
```

and instrument at the allocator boundary in-process, which for Zig is a wrapping allocator (`references/zig.md` has the pattern). In-process instrumentation is usually more informative than any external tool here, because it can attribute by subsystem rather than by call stack.

Also check the *shape* of allocation, not just the volume: many small short-lived allocations in a hot loop are an arena/pool opportunity; a few enormous ones are an `mmap` threshold and page-fault story. These have completely different fixes.

## Phase 3C — Off-CPU, blocking, and contention

When cores are idle but latency is bad, the time is being spent *not running*. On-CPU flamegraphs are blind to this — the single most common reason a profiling session reaches a wrong conclusion.

Cheap signals, in order of cost:

1. `/proc/<pid>/status` — `voluntary_ctxt_switches` (blocking) vs. `nonvoluntary_ctxt_switches` (preemption). The ratio tells you which story you're in.
2. `/proc/<pid>/task/*/stack` and `wchan` — a coarse snapshot of where threads are parked. Sample it a few times; if the same `wchan` dominates, you have your answer for free.
3. `perf trace -s -p <pid> -- sleep 10` — syscall counts and total time per syscall. Catches "we call `futex` 2 million times a second" and "we're spending 80% of wall time in `recvmmsg`" immediately.
4. `perf sched record` / `perf sched latency` — scheduler-level wakeup and run-queue latency. Needs `CONFIG_SCHEDSTATS` and appropriate permissions.

For lock contention specifically: high `futex` syscall counts plus low IPC plus idle cores is the classic triad. `references/cpu.md` covers narrowing it to a specific lock. On multicore, also check for **false sharing** (`perf c2c record` / `perf c2c report` where available) before assuming the lock itself is the problem — two hot atomics on the same cache line look exactly like contention and are fixed with padding, not with a different lock.

## Solana / validator-node work

When the target is the validator node, read `references/solana-node.md` before drilling in. It maps symptoms onto subsystems (gossip/CRDS, TPU/QUIC ingest, sigverify, PoH, banking/execution, accounts DB, blockstore, turbine/shreds, replay, snapshots, RPC), gives the per-stage latency budgets that matter (a 400 ms slot is the master clock everything else is measured against), and lists what to instrument in each stage.

The framing that matters most: for a validator, **the number that decides whether the node is healthy is whether each stage finishes inside its slot budget**, not average throughput. Report per-stage time distributions against budget, and treat p99 as the headline. A node with excellent average replay time that misses the budget 2% of the time is falling behind.

## Data-collection protocol

Repeatable numbers come from a protocol, not from care. Follow this and say in the report that you did:

- **Warm up.** Discard the first 30–60 s (JIT-less native code still has cold caches, cold page tables, lazy `mmap` population, and unfilled buffers).
- **Steady state.** Profile a window where the workload is stationary. If it isn't stationary, profile each regime separately rather than averaging across a transition.
- **Repeat ≥ 3 times.** Report median and spread. A single run is an anecdote. If run-to-run spread exceeds the effect you're claiming, you have measured noise — say so instead of reporting the mean.
- **Interleave A/B.** A, B, A, B, A, B — never AAA then BBB. This is the cheapest defense against drift.
- **Record the environment.** Kernel version, CPU model, core count, governor, THP setting, NUMA topology, container limits, and the exact build flags. Put it in the report appendix. Half of all "we can't reproduce your finding" is an environment difference.
- **Change one thing at a time**, and re-measure after each change rather than stacking optimizations and measuring once.

## Reporting

Two output modes; pick by what was asked.

**Triage answer** — for a direct question ("why is this pegging a core?"). A short verdict: what's bound, the evidence in 3–5 numbers, the top contributors, and the one or two things worth doing. No template, no headers, no filler.

**Full report** — for "analyze this", "write up the performance of X", a regression investigation, or anything the user will show someone else. Use the structure in `references/report-template.md`. Its non-negotiable properties:

- **Separate measurement from interpretation.** A "Findings" section of what the numbers say, and a distinct "Analysis" section of what you think they mean. Readers must be able to reject your reasoning while keeping your data.
- **Every claim carries its evidence and its uncertainty.** Number, how it was measured, sample count, spread.
- **Recommendations are ranked by expected win ÷ effort**, each with an estimated ceiling and how to verify it afterwards.
- **State what you could not measure.** A PMU-less VM, missing symbols in a shared library, a workload you couldn't reproduce — these belong in the report, not in your head. An analysis that hides its blind spots invites someone to act on it beyond what it supports.

When the report is something the user will keep, revisit, or share, publish it as an artifact rather than only leaving it in the conversation, and attach the flamegraph SVGs alongside it.

## Anti-patterns worth naming

- **Optimizing without a baseline.** If you can't measure the before, you can't claim the after.
- **Profiling a debug build.** Allocator and safety-check overhead dominates; the ranking is fiction.
- **Trusting a flamegraph with broken stacks.** A wide `[unknown]` or a lawn of one-frame stacks means fix the build, not squint harder.
- **Reporting percentages without a denominator.** "50% of samples" is meaningless if the process was 3% busy.
- **Micro-optimizing a 2% function.** Amdahl's law is not negotiable; state the ceiling before starting work.
- **Confusing correlation in a timeline with causation.** RSS rising when a subsystem starts is a hypothesis, not a finding — confirm it by turning the subsystem off or instrumenting it.
- **Averaging over a phase transition.** Snapshot generation and steady-state replay are different programs; averaging them describes neither.
- **Assuming the allocator is the problem** because it appears in many stacks. Allocators appear everywhere by construction; check allocation *rate* and *site* before blaming them.

## Bundled scripts

All are dependency-light (bash + coreutils + Python 3, `perf` where relevant) and safe to run against a live process. Each prints a header describing what it collected.

| Script | Purpose |
|---|---|
| `scripts/env_check.sh` | Tool availability, perf permissions, PMU access, symbol/frame-pointer check on a binary, environment capture for the report appendix |
| `scripts/triage.sh` | Phase-2 snapshot: per-thread CPU, memory accounting, fault and context-switch rates, `perf stat` counters, derived IPC |
| `scripts/cpu_profile.sh` | `perf record` → folded stacks → flamegraph SVG, with automatic `fp`/`dwarf` selection and a pure-Python renderer fallback |
| `scripts/mem_watch.sh` | Time-series CSV of RSS/anon/file/PSS/faults for growth-vs-leak-vs-fragmentation analysis |
| `scripts/flamegraph.py` | Standalone folded-stacks → SVG renderer (no network, no Perl) |

Run each with `-h` for usage. If a script fails because a tool is missing, fall back to the raw commands in this file and in `references/` rather than abandoning the phase — every script here is a convenience wrapper around commands you can run by hand.