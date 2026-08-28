# Memory Analysis Reference

Contents:
1. Linux memory accounting — what each number actually means
2. The three memory problems and how to tell them apart
3. Time-series workflow
4. Allocation-site attribution
5. Leak hunting
6. Fragmentation and RSS that won't come down
7. Page faults, THP, and huge pages
8. NUMA
9. Memory bandwidth and the memory wall
10. Allocation-shape guidance
11. Failure modes and fixes

---

## 1. Linux memory accounting

Nearly every confused memory discussion is two people using different numbers. Fix the vocabulary first.

**`/proc/<pid>/status`:**

| Field | Meaning |
|---|---|
| `VmPeak` | Peak virtual size. Mostly meaningless on its own — virtual address space is free. |
| `VmSize` | Current virtual size. Large values are normal (thread stacks, reserved arenas, mmap'd files). Do not report this as "memory used". |
| `VmHWM` | **Peak** resident set. The number that matters for an OOM postmortem. |
| `VmRSS` | **Current** resident set — physical pages actually mapped. The headline number. |
| `RssAnon` | Resident anonymous memory: heap, stacks. Grows with allocation. |
| `RssFile` | Resident file-backed memory: the binary, shared libraries, `mmap`'d files. |
| `RssShmem` | Shared memory / tmpfs. |
| `VmData` / `VmStk` / `VmExe` / `VmLib` | Virtual sizes by segment class. |
| `VmSwap` | Swapped out. Non-zero plus slow = you have found the problem. |
| `Threads` | Thread count; each has a stack (default 8 MB virtual, resident as touched). |

**`/proc/<pid>/smaps_rollup`** (cheap, aggregated — prefer it over parsing `smaps`):

| Field | Meaning |
|---|---|
| `Rss` | Same as `VmRSS`. |
| `Pss` | **Proportional set size** — shared pages divided by sharer count. The right number when several processes share libraries or memory. |
| `Private_Clean` / `Private_Dirty` | Pages only this process holds. `Private_Dirty` is what the process would need swap or an OOM kill to release — the truest "this process's memory". |
| `Shared_Clean` / `Shared_Dirty` | Shared with other processes. |
| `AnonHugePages` | Transparent huge pages backing anonymous memory. |
| `Swap` / `SwapPss` | Swapped, absolute and proportional. |

**Rule of thumb:** report `VmRSS` for the headline, `Private_Dirty` when there is sharing, `VmHWM` for OOM analysis, and never `VmSize`.

**`/proc/<pid>/stat`** fields 10–12: `minflt`, `cminflt`, `majflt`. Sample twice and difference for a fault *rate*.

**System-wide context:** `/proc/meminfo` (`MemAvailable` is the one to watch, not `MemFree`), `free -m`, `/proc/pressure/memory` (PSI — `some avg10 > 1%` means real stalling on memory reclaim).

**Containers/cgroups v2:** the kernel's view of the process is not the limit that kills it.

```
/sys/fs/cgroup/memory.current        # what the cgroup is charged
/sys/fs/cgroup/memory.max            # the hard limit
/sys/fs/cgroup/memory.high           # throttling threshold
/sys/fs/cgroup/memory.stat           # anon, file, slab, and reclaim counters
/sys/fs/cgroup/memory.events         # 'oom' and 'oom_kill' counts, 'high' throttle events
```

`memory.current` includes page cache charged to the cgroup, which is why a container can be OOM-killed while the process RSS looks fine. Check `memory.events` before concluding the application leaked.

---

## 2. The three memory problems

| | Leak | Growth | Fragmentation / retention |
|---|---|---|---|
| **RSS over time** | Monotonic, never plateaus | Rises, then plateaus at a workload-dependent level | Rises slowly, plateaus poorly, doesn't fall after load drops |
| **Live allocation count** | Grows without bound | Grows then plateaus | Flat or falling |
| **Allocator "in use" vs. RSS** | Both grow together | Both grow together | **Allocator flat while RSS grows** — the tell |
| **Restart behavior** | Fixes it until it recurs | Same steady state returns | Fixes it, recurs slowly |
| **Fix** | Find the missing free | Bound the cache/index, or accept it | Arena/pool the churn, tune allocator, `malloc_trim` |

The distinguishing measurement is always **application-level live bytes vs. kernel-level RSS, plotted together over time.** If you take one thing from this file: instrument your allocator to expose live bytes, and sample it alongside `/proc/<pid>/status`. Everything else is downstream of that one chart.

---

## 3. Time-series workflow

```bash
scripts/mem_watch.sh <pid> 5 720 > mem.csv    # every 5 s for 1 hour
```

Columns: timestamp, `VmRSS`, `RssAnon`, `RssFile`, `VmSwap`, `Pss`, `Private_Dirty`, `minflt`/s, `majflt`/s, `Threads`.

Questions to answer from it, in order:

1. **Is the RSS slope positive over the whole window?** Fit a line. A 40 MB/hour slope on a 3-day uptime is 2.8 GB — that's your OOM.
2. **Does it plateau?** Plateau = growth, not leak. Note the plateau level and what workload parameter sets it.
3. **Anon or file?** `RssAnon` growing = heap. `RssFile` growing = page cache from `mmap`'d files (often fine — the kernel reclaims it, unless a cgroup limit intervenes).
4. **Is it stepwise or smooth?** Steps mean a discrete event (a snapshot, a rehash, an epoch boundary). Correlate step timestamps with logs. Smooth means per-request accumulation.
5. **Does it come back down after load stops?** No → retention or leak. Partially → fragmentation.
6. **`majflt`/s non-zero?** You are swapping or thrashing mapped files; latency numbers from this window are contaminated.

Correlate the series with application events by logging a marker line into the same timeline (subsystem start, snapshot begin/end, epoch change).

---

## 4. Allocation-site attribution

**In-process instrumentation is the best tool here** and is worth building once. Wrap the allocator, count bytes and call counts, tag by subsystem. For Zig the pattern is in `references/zig.md`. It beats external tools because it can attribute by *logical subsystem* rather than by call stack, which is what the eventual fix needs.

**External approximations, in increasing cost:**

```bash
# First-touch attribution: where anonymous memory becomes resident
perf record -F 99 -g -e page-faults -p <pid> -- sleep 30
perf report --stdio -g graph,1

# Kernel-level page allocation (needs tracepoint permission)
perf record -e kmem:mm_page_alloc -g -p <pid> -- sleep 10

# Attribute mmap/brk calls
perf trace -e mmap,munmap,brk,madvise -p <pid> -- sleep 10
```

`page-faults` sampling is the highest-value external technique: it shows the stacks that cause memory to become resident, which is much closer to "who is responsible for RSS" than a CPU profile is.

**If the binary links libc's malloc** (Zig's `c_allocator`, or any C dependency):

```c
malloc_stats();     /* prints arena stats to stderr */
struct mallinfo2 mi = mallinfo2();  /* uordblks = in-use bytes */
```

Environment knobs worth trying before writing code:

```bash
MALLOC_ARENA_MAX=2        # cap per-thread arenas; big RSS win on many-threaded processes
MALLOC_MMAP_THRESHOLD_=131072   # send large allocations straight to mmap so free() returns them
MALLOC_TRIM_THRESHOLD_=131072
```

`MALLOC_ARENA_MAX` is the single most effective one-line fix for "RSS is 4× what the allocator says" on a process with many threads, because glibc creates up to `8 × ncores` arenas by default and each retains its own free memory.

---

## 5. Leak hunting

Order of escalation:

1. **Allocator leak detection.** For Zig, `std.heap.DebugAllocator` / `GeneralPurposeAllocator` with `.deinit()` returning `.leak`, plus stack traces on the leaked allocations. This catches the majority of real leaks, in-process, with no extra tooling. Details in `references/zig.md`.
2. **A tracking allocator with tagging.** When the leak survives a clean shutdown check, tag allocations by subsystem and dump live-bytes-per-tag periodically. The tag whose live bytes only ever rise is your culprit, and you've narrowed it to a subsystem without any stack analysis.
3. **Valgrind memcheck**, on a `Debug` or `ReleaseSafe` build:
   ```bash
   valgrind --leak-check=full --show-leak-kinds=all --track-origins=yes ./binary
   ```
   Accurate and thorough; 20–50× slowdown makes it impractical for a full node under load, but excellent on a targeted reproduction or a unit-test harness. Zig's `std.valgrind` client requests let you annotate custom allocators so Valgrind understands pool memory.
4. **Massif / heaptrack**, when available, for a heap profile over time:
   ```bash
   valgrind --tool=massif --massif-out-file=massif.out ./binary && ms_print massif.out
   heaptrack ./binary && heaptrack_print heaptrack.*.zst | head -60
   ```
5. **Differential heap snapshots.** Dump live-allocation-by-tag (or by size class) at T0 and T0+1h under identical load; diff. What grew is the leak. This works when nothing else is available and is often the fastest path in a production-like environment.

**Distinguish a leak from unbounded growth by design.** An index that grows because you never evict is not a leak — every allocation has a live owner. It needs a bound (LRU, TTL, epoch-based pruning), not a `free`. Frame the recommendation accordingly, because "fix the leak" sends someone hunting for a missing deallocation that doesn't exist.

---

## 6. Fragmentation and RSS that won't come down

Signature: allocator reports flat or falling in-use bytes while `VmRSS` stays high or climbs.

Causes and fixes:

- **Many arenas retaining free memory** (glibc, many threads) → `MALLOC_ARENA_MAX`.
- **Freed memory above the trim threshold never returned** → call `malloc_trim(0)` at a quiet point, or lower `MALLOC_TRIM_THRESHOLD_`.
- **Long-lived small allocations interleaved with short-lived ones**, so no page is fully free → separate lifetimes into different arenas/pools. This is the structural fix and usually the right one.
- **Size-class churn** — allocations that oscillate across a size-class boundary → normalize sizes, or use a pool.
- **A custom allocator that never releases to the OS** → check whether it calls `madvise(MADV_DONTNEED)` / `munmap` on release; many arena implementations deliberately don't.

Verification that it *is* fragmentation and not a leak: at a quiet moment, force whatever release path exists (trim, arena reset, cache flush) and see whether RSS drops. If it drops, the memory was retained, not leaked.

---

## 7. Page faults, THP, and huge pages

**Minor faults** are cheap individually but a high steady rate (hundreds of thousands per second) means constant first-touch of new memory — a signal of allocation churn, and of memory being returned to and re-obtained from the OS repeatedly. Look for `madvise(MADV_DONTNEED)` thrash.

**Major faults** are milliseconds each. A non-zero steady rate means swapping or file-mapped I/O in the hot path, and it invalidates any latency measurement taken during that window.

```bash
perf stat -e minor-faults,major-faults -p <pid> -- sleep 10
awk '{print "minflt="$10, "majflt="$12}' /proc/<pid>/stat
```

**Transparent Huge Pages:**

```bash
cat /sys/kernel/mm/transparent_hugepage/enabled     # always | madvise | never
cat /sys/kernel/mm/transparent_hugepage/defrag
grep AnonHugePages /proc/<pid>/smaps_rollup
grep -E 'thp_fault_alloc|thp_collapse_alloc' /proc/vmstat
```

THP is a real win for large working sets — it cuts dTLB misses substantially, which matters for anything doing random access over multi-gigabyte structures (an accounts index, a large hash map). The cost is allocation-latency spikes when `defrag` is aggressive and internal fragmentation from 2 MB granularity. For a latency-sensitive node the usual setting is `madvise` with explicit `madvise(MADV_HUGEPAGE)` on the big long-lived regions, rather than `always`.

Measure the benefit directly: `perf stat -e dTLB-load-misses,dTLB-store-misses` before and after.

**Explicit huge pages** (`hugetlbfs`) give guaranteed backing without defrag latency, at the cost of preallocation and operational complexity. Worth it only for a large, fixed, long-lived region.

---

## 8. NUMA

Only relevant on multi-socket machines — check first: `numactl --hardware` or `lscpu | grep -i numa`. On a single node, skip this section.

```bash
numactl --hardware                  # nodes, sizes, distances
numastat -p <pid>                   # per-node resident memory for this process
grep -E 'numa_hit|numa_miss|numa_foreign' /proc/vmstat
perf stat -e node-loads,node-load-misses -p <pid> -- sleep 10
```

`numa_miss` / `numa_foreign` climbing means threads are touching memory on a remote node — typically a 1.5–2× latency penalty on those accesses. Fixes: pin threads and allocate locally (`numactl --cpunodebind=0 --membind=0`), first-touch the memory from the thread that will use it, or shard the data structure per node.

The classic mistake: one thread allocates and initializes a huge buffer, then worker threads on the other socket use it. First-touch policy put all of it on node 0.

---

## 9. Memory bandwidth

When backend-stall percentage is high, cache miss rates are high, and prefetching won't help, you may be bandwidth-limited rather than latency-limited. The distinction matters: latency-bound is fixed by layout and prefetch, bandwidth-bound is fixed only by moving less data.

```bash
perf stat -M MemoryBW -a -- sleep 10                # if the metric group exists
perf list metricgroup | grep -i -E 'memory|bw'
perf stat -e uncore_imc/cas_count_read/,uncore_imc/cas_count_write/ -a -- sleep 10  # Intel, needs root
```

Multiply CAS counts by 64 bytes for bytes moved. Compare against the platform's theoretical peak (channels × transfer rate). Above ~70% of peak, you are bandwidth-bound and the only real fixes are: compress the data, shrink the structs, improve locality so the same bytes are reused, or process in cache-sized tiles.

---

## 10. Allocation shape

The shape of allocation traffic determines the fix more than the volume does.

| Shape | Cost | Fix |
|---|---|---|
| Many small, short-lived, phase-scoped | Allocator CPU, fragmentation | **Arena** — allocate freely, reset once per phase. Free is O(1) for everything. |
| Many small, fixed-size, long-lived churn | Allocator CPU, fragmentation | **Pool / free-list** of fixed-size slots |
| Small and transient inside one function | Allocator CPU | Stack buffer / `FixedBufferAllocator` over a stack array |
| Few, very large, long-lived | Page faults, THP interaction | Direct `mmap`, preallocate, `madvise(MADV_HUGEPAGE)` |
| Growing collections with known upper bound | Repeated realloc + copy | Reserve capacity up front |
| Per-request buffers of similar size | Churn | Reusable buffer pool keyed by size class, returned to the pool on request completion |

For a validator, the phase structure is a gift: per-slot and per-batch work is naturally arena-shaped. An arena reset at the end of each slot eliminates an entire class of allocator cost and fragmentation, and makes the memory profile trivially bounded and predictable.

---

## 11. Failure modes and fixes

| Symptom | Likely cause | Next step |
|---|---|---|
| RSS >> allocator's in-use bytes | Arena retention / fragmentation | `MALLOC_ARENA_MAX`, `malloc_trim`, arena redesign |
| `VmSize` huge, `VmRSS` small | Reserved-but-untouched address space | Normal. Don't report `VmSize`. |
| Container OOM-killed, process RSS looked fine | Page cache charged to cgroup | `memory.stat`, `memory.events`; consider `madvise(MADV_DONTNEED)` or direct I/O |
| RSS drops when load stops | Retention, not leak | Confirm with a forced trim/reset |
| RSS steps up at intervals | Discrete event (rehash, snapshot, epoch) | Correlate timestamps with logs |
| Growth only under one workload | Unbounded per-request retention | Tag allocations by subsystem |
| High `minflt` rate, flat RSS | Alloc/free churn returning pages to the OS | Pool or arena the churn |
| High `majflt` | Swapping or mapped-file I/O | Fix memory pressure first; latency data from this window is invalid |
| Valgrind reports "still reachable" only | Not a leak — global/singleton state alive at exit | Usually ignorable; check it's bounded |