# Solana Validator Node: Performance Reference

This file maps validator subsystems onto what to measure, where the CPU and memory usually go, and which numbers actually indicate health. It assumes the node is a full validator implementation (Zig, in this project's case) being compared against or coexisting with Agave and Firedancer.

**Protocol constants drift.** Slot time, compute-unit limits, shred sizes, and fanouts have all changed across releases and some are being actively tuned. The numbers below are the long-standing defaults and are given so you know the *shape* of each budget — verify the current values against the protocol/cluster the node targets before putting a specific figure in a report.

Contents:
1. The master clock: why everything is a slot budget
2. Subsystem map — hot paths and what to measure
3. Symptom → subsystem lookup
4. Memory profile of a validator
5. Reproducing load without mainnet
6. Metrics worth exporting permanently
7. Comparing against Agave / Firedancer
8. Validator-specific pitfalls

---

## 1. The master clock

A Solana slot targets **400 ms**, produced as a fixed number of PoH ticks (traditionally 64 ticks/slot at 160 ticks/second). An epoch is 432,000 slots (~2 days). Everything else derives from this:

- **Replay must finish a slot in well under 400 ms**, sustained, or the node falls behind and never catches up. There is no backpressure — the cluster does not wait.
- **As leader, the node must ingest, verify, schedule, execute, and shred a block inside its slot**, while simultaneously broadcasting.
- **Vote latency** determines whether votes land in time to earn credits; a node that replays fine but votes late still underperforms.

This reframes every performance question. **The headline metric is not throughput or average latency — it is the fraction of slots that finish inside budget, and the p99 of each stage.** A node with a 120 ms mean replay time that spikes past 400 ms on 2% of slots is a failing node, and no average will tell you that. Report distributions, always.

Practical consequence for measurement: instrument per-stage timing with histograms (see the histogram snippet in `references/zig.md`), keyed by slot, and report p50/p90/p99/max against budget. A CPU flamegraph tells you where the time goes; only the per-slot histogram tells you whether it matters.

---

## 2. Subsystem map

### Ingest: TPU / QUIC

The transaction ingest path. Packets arrive over QUIC (staked and unstaked connection pools with different limits), are deserialized, batched, and passed on.

- **Typical cost:** syscall overhead, per-packet allocation, QUIC crypto (TLS handshakes and per-packet AEAD), connection-table management, deserialization.
- **Measure:** packets/s in and dropped, per-packet processing time, `recvmsg` vs. `recvmmsg` syscall counts (`perf trace -s`), connections opened/s (handshake cost is much higher than steady-state packet cost), batch sizes actually achieved.
- **Common findings:** per-packet `recvmsg` instead of `recvmmsg` (usually the biggest single win in this stage), an allocation per packet instead of a buffer pool, a lock on the shared connection table, and handshake storms from unstaked peers dominating CPU.
- **Memory:** per-connection state × connection count is the growth term. Confirm it is bounded and that closed connections are actually reaped — this is a classic slow-leak location.

### Signature verification

Ed25519 verification over incoming transactions and votes. Historically one of the largest single CPU consumers on a validator.

- **Typical cost:** dominated by scalar multiplication; scales linearly with transaction rate.
- **Measure:** signatures/s, time per batch, batch sizes, and CPU share of the verify functions. Check whether batch verification is actually being used — batched Ed25519 verification is several times faster per signature than one-at-a-time.
- **Common findings:** batches too small to amortize setup; verification on the ingest thread instead of a dedicated pool; no early rejection of malformed packets before the expensive path; missing CPU feature use (AVX2/AVX-512) in the crypto backend.
- This stage is where `-Dcpu=native` / explicit feature targeting shows up most dramatically. Verify with `perf annotate` that wide instructions are actually emitted.

### PoH (Proof of History)

A sequential SHA-256 hash chain, traditionally a fixed number of hashes per tick with 64 ticks per slot.

- **Fundamentally single-threaded and latency-critical.** It cannot be parallelized; it can only be made faster per hash.
- **Measure:** hashes/s achieved vs. required, jitter in tick emission, whether the PoH thread is ever preempted or migrated.
- **Common findings:** the PoH thread sharing a core with other work; no thread pinning; not using SHA-NI hardware instructions where available (this is a multiple, not a percentage); cache-line contention on the record/mixin queue between PoH and the banking stage.
- **This is the stage where thread pinning and isolation pay off most.** If PoH jitter is the symptom, look at `cpu-migrations` and involuntary context switches for that TID before anything else.

### Banking / execution stage

Schedules and executes transactions against the bank state; runs the SVM/BPF VM.

- **Typical cost:** account locking and conflict detection, VM execution (interpretation or JIT), account loading from the accounts DB, compute-unit metering.
- **Measure:** transactions/s executed, per-transaction execution time distribution, lock-conflict/retry rate, scheduler queue depths, CU consumed vs. block limit, thread utilization *balance* across banking threads.
- **Common findings:** the scheduler serializing on a hot account (a popular program or a market account) — visible as one busy thread and many idle ones; lock-table contention; account loading dominating actual execution; VM dispatch overhead in an interpreter (frontend-bound in the top-down sense).
- **The imbalance check is the highest-yield first measurement here:** per-thread CPU from `perf stat --per-thread`. If banking threads are unevenly loaded, that is the finding, and no whole-process flamegraph will show it.

### Accounts DB and index

The largest memory consumer in a validator, by a wide margin.

- **Typical cost:** index lookups (hash map over pubkeys), account data reads from storage files, cache management, background cleaning/shrinking/compaction, snapshot generation.
- **Measure:** index size (entries and bytes), cache hit rate, account load latency distribution, background task CPU, and the RSS contribution of the index vs. the data cache.
- **Common findings:** the index being the dominant RSS term and growing with cluster state (growth, not a leak — the fix is a bound or a disk-backed tier, not a missing free); random-access pointer chasing over a multi-GB index producing high dTLB and LLC miss rates (this is the strongest THP/huge-page candidate in the whole node); background cleaning stealing CPU from replay at exactly the wrong moment.
- **Memory analysis here is mostly about *retention policy*, not leaks.** Instrument live entries per structure, not just bytes.

### Blockstore / ledger

Persistent storage of shreds and blocks.

- **Measure:** write amplification, compaction CPU and I/O, fsync latency (`perf trace -s` — the `max` column), read latency for replay, disk queue depth (`iostat -x 1`).
- **Common findings:** compaction spikes correlating with missed slot budgets; fsync on the hot path; page-cache pressure evicting accounts data.
- **A major fault rate above ~0 during replay invalidates your latency numbers** — fix the I/O story before interpreting anything else.

### Turbine / shred handling

Block propagation: shredding, FEC encoding (Reed-Solomon), signing, fanout transmission; and on the receive side, deshredding, FEC recovery, and reassembly.

- **Measure:** shreds/s in and out, FEC recovery rate (high recovery = packet loss upstream, and recovery is expensive), retransmit CPU, per-shred processing time.
- **Common findings:** per-shred allocation; Reed-Solomon encode/decode not using a SIMD backend; duplicate-shred detection doing a hash per shred with a contended map.

### Gossip / CRDS

Cluster metadata dissemination: push/pull with bloom filters over the CRDS table.

- **Typical cost:** bloom filter construction and evaluation, CRDS table locking, pull-response construction, signature verification on gossip messages.
- **Measure:** CRDS table size and growth, gossip CPU share, lock hold times on the table, pull-request rate and response sizes.
- **Common findings:** gossip CPU scaling badly with cluster size; a global lock on the CRDS table contended by many threads; bloom filter allocation churn; **memory growth from CRDS entries not being pruned** — a very common slow-leak location in a young implementation.

### Replay

Re-executes blocks received from the network: entry verification (PoH hash chain check), transaction verification, and execution.

- **Measure:** per-slot replay time distribution against 400 ms, split into entry verify / sigverify / execute / commit. This split is the most valuable single measurement in the whole node.
- **Common findings:** PoH entry verification not parallelized across entries; replay competing with background accounts-DB work for cores; account loading serialized.

### Snapshots

Periodic full and incremental snapshot generation and archival.

- **Typical cost:** a large burst of I/O, compression CPU, and memory.
- **Measure:** duration, peak RSS during generation (this is often the `VmHWM` that explains an OOM), and the impact on concurrent replay latency.
- **Common findings:** snapshot generation causing slot-budget misses; peak memory during snapshotting setting the machine's RAM requirement even though steady state is far lower. **Always check `VmHWM` against a snapshot window before sizing a machine.**

### RPC

Serves queries. Often the cause when "the validator is slow" turns out to be unrelated to consensus.

- **Measure:** whether RPC threads share cores with consensus-critical stages; per-method latency; memory held by large responses.
- **Common finding:** a single expensive RPC method (a large `getProgramAccounts` scan) periodically consuming cores and blowing the replay budget. Isolate RPC from consensus threads before optimizing anything else here.

---

## 3. Symptom → subsystem lookup

| Symptom | Look first at |
|---|---|
| Falling behind the cluster / increasing slot lag | Replay time distribution; then accounts DB load latency, entry verification parallelism |
| Missed leader slots / late blocks | Banking stage scheduling, PoH jitter, shredding + broadcast |
| Late votes despite fine replay | Vote path latency, thread scheduling/priority for the voting path |
| One core pegged, others idle | PoH (expected), or a serialization bug in a stage that should be parallel |
| CPU fine, latency bad | Off-CPU: locks, fsync, I/O (`references/cpu.md` §7) |
| RSS growing over days | Accounts index (growth), CRDS (often a real leak), connection state (leak), blockstore caches |
| Periodic latency spikes | Snapshot generation, blockstore compaction, accounts-DB cleaning, epoch boundaries, index rehashing |
| Packet drops under load | TPU ingest syscall rate and batching; sigverify throughput ceiling |
| High CPU at low transaction rate | Gossip, QUIC handshake churn from unstaked peers, RPC |
| Sudden regression after a change | Differential profile against the previous build (`references/cpu.md` §6) |

---

## 4. Memory profile of a validator

Expected steady-state ranking, largest first: **accounts index and cache** ≫ blockstore caches and page cache ≫ CRDS/gossip state ≫ per-connection and per-packet buffers ≫ everything else.

What this means for analysis:

- Any memory investigation should first establish **how much of RSS is the accounts index**, because if it's 80%, nothing else matters. Instrument it with its own tracking allocator (`references/zig.md` §4).
- **Peak, not steady state, sizes the machine.** Snapshot generation and epoch boundaries produce the peak. Always report `VmHWM` alongside `VmRSS`, and identify which event produced it.
- **Growth vs. leak matters more here than in most systems**, because several structures grow legitimately with cluster state. Classify before recommending (see the table in `references/memory.md` §2). "The accounts index grew 2 GB" may be entirely correct behavior.
- **Page cache interacts with cgroup limits.** A containerized validator doing heavy ledger I/O can be OOM-killed with a healthy-looking process RSS. Check `memory.current` and `memory.events`, not just `/proc/<pid>/status`.
- **Per-slot work is arena-shaped.** The slot boundary is a natural arena reset point; recommending arenas for per-slot allocation is usually both a CPU and a memory win, and it makes the memory profile predictable.

---

## 5. Reproducing load without mainnet

You cannot profile what you cannot reproduce. Options, in increasing fidelity:

1. **Microbenchmarks per stage.** Fastest iteration; the right tool for sigverify, PoH hashing, shred encode/decode, and serialization. Use `perf stat -r 5` for repeat statistics.
2. **Replay a recorded ledger segment.** The highest-value harness for a validator: take a snapshot plus a ledger range and replay it repeatedly. It is deterministic, covers the real replay path end to end, and makes A/B comparison meaningful. Build this early if it doesn't exist — it pays for itself immediately.
3. **Synthetic transaction load** against the TPU with a generator, to exercise ingest, sigverify, and banking under controlled rates. Vary the rate to find the knee, not just one point.
4. **Testnet/devnet.** Real protocol behavior, real gossip, real peers, but non-reproducible and noisy. Good for finding problems, poor for measuring fixes.
5. **Mainnet.** Observation only. Never the place to A/B a change.

For any of these, hold the workload fixed and vary one thing. A benchmark whose input changes between runs measures nothing.

---

## 6. Metrics worth exporting permanently

Profiling is for investigation; metrics are for noticing. A validator should continuously export at minimum:

- Per-stage duration histograms (replay, entry verify, sigverify, execute, commit, shred, broadcast) with p50/p90/p99/max per slot.
- Slot lag behind the cluster; count of slots exceeding budget.
- Per-subsystem live bytes and allocation counts (from the tracking allocators).
- Process `VmRSS`, `VmHWM`, `RssAnon`, major fault rate.
- Queue depths and drop counters at every stage boundary — a drop counter that only increments under load is the cheapest bottleneck detector that exists.
- Thread-level CPU utilization, so imbalance is visible without a profiler.
- Accounts index entry count and cache hit rate.

Queue depth plus drop counters at each boundary is worth emphasizing: with them, "which stage is the bottleneck" is answered by reading a dashboard rather than by running a profiler at all. Recommending them is often more valuable than any individual optimization you'll find.

---

## 7. Comparing against Agave / Firedancer

When the question is "why are we slower than X":

- **Compare stage by stage, not end to end.** An end-to-end gap tells you nothing actionable; a per-stage table shows you the two stages that account for it.
- **Normalize the workload.** Same ledger segment, same snapshot, same machine, same CPU governor, interleaved runs. Anything else is not a comparison.
- **Check the obvious asymmetries first:** CPU feature targeting (does the reference build use AVX-512 or SHA-NI paths you don't?), batch sizes, thread counts and pinning, whether the reference offloads a stage (GPU sigverify, kernel-bypass networking) that you do not.
- **Firedancer's architecture is a different design point** — tile-based, kernel-bypass networking, aggressive pinning. Comparing a conventional-threading implementation against it stage-for-stage will show gaps that are architectural, not implementation bugs. Say which gaps are which; that distinction is the most useful thing such a report can contain.
- **Sig (Syndica's Zig validator)** is the closest architectural comparison for a Zig implementation and worth checking for prior art on stage decomposition and allocator strategy.

---

## 8. Validator-specific pitfalls

- **Profiling an idle node.** A validator not in a leader slot and not under transaction load is running a completely different program. Make sure the profile window covers the behavior in question.
- **Averaging across slot phases.** Leader slots, replay-only slots, epoch boundaries, and snapshot windows are different workloads. Separate them.
- **Ignoring the tail.** Mean replay time is nearly useless. The distribution is the measurement.
- **Blaming the code for an I/O problem.** Check major faults and disk latency before interpreting any CPU profile taken under I/O pressure.
- **Treating index growth as a leak.** Classify first (`references/memory.md` §2).
- **Optimizing a stage that isn't on the critical path.** Gossip CPU looks alarming and often isn't the reason slots are late. Confirm against the per-slot budget breakdown.
- **Comparing against a differently-configured reference node.** Snapshot interval, RPC enabled/disabled, index configuration, and account-index secondary indexes all change the profile dramatically.
- **Forgetting that the cluster is the load generator.** Cluster-wide transaction rate varies hour to hour; a "regression" observed on mainnet across a deploy may be the cluster, not the deploy. Interleave, or replay a fixed ledger.