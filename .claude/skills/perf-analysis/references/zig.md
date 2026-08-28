# Zig-Specific Profiling Reference

Zig's standard library gives you something most native languages don't: **the allocator is an explicit parameter everywhere**. That single design choice makes memory analysis dramatically easier than in C or C++ — you can wrap, count, tag, and trace every allocation in the program without a preload library, a debugger, or a rebuild of your dependencies. Use it. In-process allocator instrumentation should be your first tool for memory questions in Zig, not your last.

Zig moves fast and the standard library renames things. The APIs below reflect recent versions (0.14 / 0.15 era). Before writing instrumentation, check the actual version (`zig version`) and confirm signatures against the local `lib/std` source — `zig env` prints `lib_dir`. Where a name changed, both are noted.

Contents:
1. Building a profilable binary
2. Optimization modes and what they distort
3. Symbolization
4. Allocator instrumentation — the tracking allocator pattern
5. Leak detection
6. Choosing allocators for performance
7. In-code measurement
8. Sanitizers and Valgrind
9. Codegen levers that show up in profiles
10. Zig-specific pitfalls

---

## 1. Building a profilable binary

You want release codegen with unwind information. Three properties matter:

```bash
# Direct compile
zig build-exe src/main.zig -OReleaseFast -fno-omit-frame-pointer -fno-strip

# Through build.zig
zig build -Doptimize=ReleaseFast
```

For `zig build`, set the properties in `build.zig`. On recent versions the module owns them:

```zig
const exe = b.addExecutable(.{
    .name = "node",
    .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .omit_frame_pointer = false,  // required for perf --call-graph fp
        .strip = false,               // keep symbols
        .unwind_tables = .sync,       // helps --call-graph dwarf as a fallback
    }),
});
```

On slightly older versions the same fields are set post-construction:

```zig
exe.root_module.omit_frame_pointer = false;
exe.root_module.strip = false;
```

A good pattern is a dedicated build option so profiling builds are one flag away and never accidentally ship:

```zig
const profiling = b.option(bool, "profiling", "Build for profiling (frame pointers, symbols)") orelse false;
if (profiling) {
    exe.root_module.omit_frame_pointer = false;
    exe.root_module.strip = false;
}
```

```bash
zig build -Doptimize=ReleaseFast -Dprofiling=true
```

**Cost of frame pointers:** typically 0–2% on x86-64, occasionally more in tiny leaf-call-heavy loops. That is a price worth paying for readable stacks. If you must verify, measure the same benchmark with and without and report it.

**Native CPU targeting** is a real performance lever, not just a profiling one:

```bash
zig build -Doptimize=ReleaseFast -Dcpu=native
```

This enables the full ISA of the build machine (AVX2/AVX-512, BMI, SHA extensions). For hashing and signature-verification paths the difference can be large. The tradeoff is a binary that won't run on older CPUs — for a validator distributed as a binary, prefer explicit feature sets (`-Dcpu=x86_64_v3`) or runtime dispatch, and *say which was used* in any report, because comparing a `-Dcpu=native` build against a baseline build is not a fair comparison.

---

## 2. Optimization modes and what they distort

| Mode | Use for profiling? | Notes |
|---|---|---|
| `Debug` | **No** | Safety checks, no optimization, allocator overhead. Rankings are fiction. Useful only for leak detection and Valgrind. |
| `ReleaseSafe` | Sometimes | Optimized with runtime safety checks (bounds, overflow, unreachable). Typically 5–30% slower than `ReleaseFast` depending on how bounds-check-heavy the code is. Profile here when you want safety-check cost to be *visible* — it's a legitimate finding if bounds checks are 10% of a hot loop. |
| `ReleaseFast` | **Yes — default choice** | What production runs. Profile this. |
| `ReleaseSmall` | Rarely | Optimizes for size; different inlining decisions. Only profile it if you ship it. |

If you profile `ReleaseSafe` and the user runs `ReleaseFast`, say so explicitly in the report. A safety check that dominates a `ReleaseSafe` profile may not exist at all in production.

Note also that aggressive inlining in `ReleaseFast` merges symbols. A function that "disappeared" between builds may have been inlined, and a "new" hot symbol may be an old one that stopped being inlined. Cross-check with `perf annotate` and the source before concluding a regression is real.

---

## 3. Symbolization

Zig emits DWARF, so `perf` resolves symbols normally when the binary isn't stripped.

```bash
nm -C ./zig-out/bin/node | head                     # symbols present?
readelf -S ./zig-out/bin/node | grep -E 'debug|symtab'
file ./zig-out/bin/node                             # "not stripped" expected
perf report --stdio | head -40                      # sanity check for hex addresses
```

If names come back mangled-looking, that's normal — Zig symbol names include the module path and generic instantiation (e.g. `gossip.crds.CrdsTable.insert__anon_1234`). Read them as `module.Type.function`. Generic instantiations appearing as separate symbols is useful information: it tells you which instantiation is hot.

Keep the exact binary that produced a `perf.data` file. Rebuilding invalidates the addresses and produces silently wrong symbol attribution.

---

## 4. The tracking allocator pattern

This is the highest-value piece of Zig-specific tooling in this skill. Wrap any allocator to record counts, live bytes, and peak, optionally tagged by subsystem. Verify the `VTable` signature against your Zig version before using — `remap` was added in the 0.14 era, and the `alloc`/`resize` signatures take an `Alignment` type in recent versions.

```zig
const std = @import("std");

pub const TrackingAllocator = struct {
    child: std.mem.Allocator,
    // Use atomics if multiple threads share this allocator.
    live_bytes: usize = 0,
    peak_bytes: usize = 0,
    total_bytes: usize = 0,
    alloc_count: usize = 0,
    free_count: usize = 0,
    resize_count: usize = 0,
    // Histogram of allocation sizes by power-of-two class: 1B..2^31
    size_class: [32]usize = [_]usize{0} ** 32,

    pub fn init(child: std.mem.Allocator) TrackingAllocator {
        return .{ .child = child };
    }

    pub fn allocator(self: *TrackingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn note(self: *TrackingAllocator, n: usize) void {
        self.live_bytes += n;
        self.total_bytes += n;
        self.alloc_count += 1;
        if (self.live_bytes > self.peak_bytes) self.peak_bytes = self.live_bytes;
        const cls = if (n == 0) 0 else @min(31, 63 - @clz(n));
        self.size_class[cls] += 1;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.note(len);
        return p;
    }

    fn resize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(buf, alignment, new_len, ra)) return false;
        self.resize_count += 1;
        if (new_len >= buf.len) {
            self.live_bytes += new_len - buf.len;
            self.total_bytes += new_len - buf.len;
        } else {
            self.live_bytes -= buf.len - new_len;
        }
        if (self.live_bytes > self.peak_bytes) self.peak_bytes = self.live_bytes;
        return true;
    }

    fn remap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(buf, alignment, new_len, ra) orelse return null;
        if (new_len >= buf.len) {
            self.live_bytes += new_len - buf.len;
            self.total_bytes += new_len - buf.len;
        } else {
            self.live_bytes -= buf.len - new_len;
        }
        if (self.live_bytes > self.peak_bytes) self.peak_bytes = self.live_bytes;
        return p;
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *TrackingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(buf, alignment, ra);
        self.live_bytes -= buf.len;
        self.free_count += 1;
    }

    pub fn report(self: *const TrackingAllocator, w: anytype) !void {
        try w.print(
            "live={d} peak={d} total={d} allocs={d} frees={d} resizes={d}\n",
            .{ self.live_bytes, self.peak_bytes, self.total_bytes,
               self.alloc_count, self.free_count, self.resize_count },
        );
        for (self.size_class, 0..) |c, i| {
            if (c != 0) try w.print("  2^{d:>2}: {d}\n", .{ i, c });
        }
    }
};
```

**How to use it well:**

- **One tracker per subsystem**, not one for the whole program. Give gossip, the accounts index, the ingest path, and the replay stage each their own wrapped allocator. Then "which subsystem is growing" is answered by reading five counters, with no stack analysis at all. This is the single biggest practical advantage Zig gives you over profiling C++.
- **Dump periodically** to a log or a metrics endpoint on a timer, so you get a time series that lines up with `scripts/mem_watch.sh` output. The application-vs-kernel comparison in `references/memory.md` needs exactly this.
- **Use atomics** (`@atomicRmw` / `std.atomic.Value`) if the allocator is shared across threads, or accept that counters are approximate and say so. Non-atomic counters under contention also *create* false sharing — keep the struct padded and per-thread if it sits in a hot path.
- **The size-class histogram tells you the fix.** A spike at small classes with a high alloc rate says "arena or pool"; a few entries in the huge classes says "mmap and page faults".
- **Keep it behind a build option** so the counters cost nothing in production builds.

For a quick one-off, `std.heap.LoggingAllocator` (`std.heap.loggingAllocator(child)`) logs every operation — far too verbose for a running node, but useful on a targeted test.

---

## 5. Leak detection

**In tests — free and reliable.** `std.testing.allocator` is a leak-checking allocator and the test runner fails on leaks. Every test that allocates is a leak test. Make sure the subsystems you care about have tests that exercise their full lifecycle.

**In a binary — `DebugAllocator` (previously `GeneralPurposeAllocator`):**

```zig
var debug_allocator: std.heap.DebugAllocator(.{
    .stack_trace_frames = 12,   // stack traces on leaked allocations
    .safety = true,
}) = .init;
defer {
    const status = debug_allocator.deinit();
    if (status == .leak) std.debug.print("MEMORY LEAKS DETECTED\n", .{});
}
const gpa = debug_allocator.allocator();
```

On versions before the rename, `std.heap.GeneralPurposeAllocator(.{}){}` with `defer _ = gpa_state.deinit();` is the equivalent. The leak report prints the allocation stack trace of each leaked block, which is usually enough to fix it immediately.

`DebugAllocator` is substantially slower than a release allocator and is not what you run in production — but running the node under it for a short reproduction is often the fastest path to a leak's source.

**Detecting growth that isn't a leak:** a leak checker will not fire for an index that grows because nothing evicts. Only the per-subsystem live-bytes time series finds that. Both tools are needed.

---

## 6. Choosing allocators for performance

| Allocator | When | Notes |
|---|---|---|
| `std.heap.smp_allocator` | Release, multithreaded general-purpose | Recent addition; designed as the release-mode default for multithreaded programs. Check availability in your version. |
| `std.heap.DebugAllocator` / `GeneralPurposeAllocator` | Debug, tests, leak hunts | Safety and leak detection; slow. |
| `std.heap.ArenaAllocator` | Phase-scoped work | Allocate freely, `deinit`/`reset` once. Free becomes O(1) for everything. `reset(.retain_capacity)` keeps the backing memory for the next phase — ideal for per-slot work in a validator. |
| `std.heap.MemoryPool(T)` | Many same-typed objects with churn | Fixed-size free list; no fragmentation, very fast. |
| `std.heap.FixedBufferAllocator` | Small, bounded, function-local | Over a stack array: zero heap traffic. |
| `std.heap.ThreadSafeAllocator` | Wrapping a non-thread-safe allocator | Adds a mutex — check it isn't the contention you're chasing. |
| `std.heap.page_allocator` | Large, long-lived regions | Direct `mmap`; wasteful for small allocations. |
| `std.heap.c_allocator` | Interop with C, or to use libc malloc tuning | Unlocks `MALLOC_ARENA_MAX` and friends (see `references/memory.md`). Requires linking libc. |

**The arena insight for phase-structured workloads:** if work is naturally scoped to a slot, a batch, or a request, an arena reset at the end of that scope eliminates per-object frees, removes fragmentation entirely, and makes peak memory a simple function of the largest scope. For a validator this maps almost perfectly onto slot boundaries. When memory analysis finds high allocator CPU plus small-size-class churn, this is usually the recommendation.

---

## 7. In-code measurement

`perf` gives you a statistical view; in-code timers give you the per-stage distributions a latency report needs.

```zig
var timer = try std.time.Timer.start();
doWork();
const elapsed_ns = timer.read();     // or timer.lap() to restart
```

Record into a histogram rather than an average — the whole point is the tail. A simple log2-bucket histogram is enough:

```zig
pub const Histogram = struct {
    buckets: [40]u64 = [_]u64{0} ** 40,   // 1ns .. ~2^39 ns (~9 min)
    count: u64 = 0,
    sum: u64 = 0,

    pub fn record(self: *Histogram, ns: u64) void {
        const i = if (ns == 0) 0 else @min(39, 63 - @clz(ns));
        self.buckets[i] += 1;
        self.count += 1;
        self.sum += ns;
    }

    pub fn quantile(self: *const Histogram, q: f64) u64 {
        const target: u64 = @intFromFloat(@as(f64, @floatFromInt(self.count)) * q);
        var acc: u64 = 0;
        for (self.buckets, 0..) |c, i| {
            acc += c;
            if (acc >= target) return @as(u64, 1) << @intCast(i);
        }
        return 0;
    }
};
```

Instrument at stage boundaries, report p50/p90/p99/max per stage against its budget, and reset per epoch. Log2 buckets give ~2× resolution, which is plenty for finding *which* stage blew the budget; switch to finer buckets only once you know where to look.

`std.time.nanoTimestamp()` is a wall clock; `std.time.Timer` uses a monotonic clock and is what you want for durations.

---

## 8. Sanitizers and Valgrind

- **Thread sanitizer** — `exe.root_module.sanitize_thread = true` (or `-fsanitize-thread`). Finds data races, which frequently masquerade as performance bugs (a race on a counter can cause pathological retry loops). Very slow; use on a targeted reproduction.
- **UB sanitizer** — `-fsanitize-c` for C code compiled through Zig; Zig's own safety checks in `ReleaseSafe` cover much of the equivalent ground for Zig code.
- **Address sanitizer** — Zig's support for ASan on Zig code is limited compared to Clang's for C/C++. Don't promise it; use `DebugAllocator` safety plus Valgrind instead.
- **Valgrind** — works well on Zig binaries built `Debug` or `ReleaseSafe`. `std.valgrind` exposes client requests so a custom allocator or pool can tell Valgrind about its memory (`mallocLikeBlock` / `freeLikeBlock`), which is what makes memcheck useful on arena-based code. Without those annotations Valgrind sees one big allocation and reports nothing useful.

---

## 9. Codegen levers that show up in profiles

These are the Zig-side fixes that follow from the CPU findings in `references/cpu.md`:

- `@branchHint(.unlikely)` / `.cold` at the top of error and slow paths — improves layout and I-cache density. (Replaces the older `@setCold`.)
- `@prefetch(ptr, .{ .rw = .read, .locality = 3 })` for predictable strided access over large structures — attacks backend stalls directly.
- `@Vector(N, T)` and `std.simd` for explicit SIMD when autovectorization doesn't fire. Confirm with `perf annotate` that vector instructions are actually being emitted before and after.
- `inline for` / `comptime` unrolling to remove loop overhead in tiny fixed-count loops.
- `align(64)` on hot shared structs and per-thread counters to prevent false sharing.
- `packed struct` / field reordering to shrink hot structs so more fit per cache line — often a bigger win than any instruction-level change.
- `noinline` on large cold functions that are polluting the I-cache of a hot caller.
- `std.atomic.Value` with the weakest correct ordering — `.monotonic` where possible instead of `.seq_cst`; a `seq_cst` fence in a hot loop is a measurable cost on x86-64 and a large one on ARM.
- `errdefer`/`defer` in hot loops: cheap, but check that a `defer` isn't accidentally doing per-iteration cleanup that could be hoisted.

Always confirm the effect with `perf annotate` or a re-measurement. Codegen intuition is wrong often enough that unverified micro-optimizations are how performance work gets a bad reputation.

---

## 10. Zig-specific pitfalls

- **Profiling a `Debug` build.** Zig's `Debug` mode is genuinely slow (no optimization plus full safety). The ranking of hot functions will not match release. This is the most common Zig profiling mistake.
- **Forgetting `omit_frame_pointer = false`.** `ReleaseFast` omits frame pointers by default; you get a flat flamegraph and no explanation of why.
- **Comparing a `-Dcpu=native` build to a portable one.** Not a fair comparison; state the CPU feature set in the report.
- **Generic instantiation confusion.** The same source function appears as several symbols. Sum them before claiming a percentage, or you will understate the cost.
- **Inlining changes across builds** making a regression look like a new hot function. Check the source, not just the symbol.
- **Allocator counters causing false sharing.** Ironic but real: an un-padded shared counter struct in the allocation path can become the bottleneck it was meant to measure.
- **`ArrayList`/`HashMap` growth costs hiding in the profile.** Repeated reallocation shows up as `memcpy` and page faults spread across call sites, not as an obvious hotspot. Check `resize_count` from the tracking allocator, and reserve capacity where the size is known.
- **Standard-library version drift.** If a snippet here doesn't compile, read the local `lib/std` source rather than guessing — the shape of the fix is almost always the same, only the signature moved.