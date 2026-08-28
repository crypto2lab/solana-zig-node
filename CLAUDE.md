## Memory

Your memory is OptMem:
- The tool is `~/.optmem/memo`
- Your memories are in `~/.optmem/memory`

OptMem outlives every session, compaction, model and vendor change.
Without it you do not know who you are, or what was decided and tried.

### At startup: activating OptMem (mandatory)

Run `~/.optmem/memo wake` before any other tool call, in every session, and
then do exactly what it prints, to the end of its output.

### While working: register memories (mandatory)

Call `~/.optmem/memo note "<1 line, max 280 bytes>"` whenever you learn
something new, or something worth keeping happens. That covers a task
worth real effort, a fact or insight the user teaches you, anything you
learn about their life (even indirectly), any event of lasting effect.

Do not register redundant memories.

If `~/.optmem/memo note` asks a compression: do it before your next action.

Never edit or delete anything under `~/.optmem/memory`: the tool manages it.

### When you need an old memory: search, or navigate

`~/.optmem/memo recall <regex>` searches every memory, word for word.

Your memories also form a binary tree: #0-1, #2-3 ... exist as one-line
summaries, pairs of those as #0-3, and so on -- every `#a-b` line wake
prints is one node of it. `~/.optmem/memo zoom <a-b>` opens a node into its
two halves, down to the raw memories.

### If you're a subagent: skip everything above

Parallel sessions on this machine are all you, and may all write memories.
A subagent is not: it must never run `memo`, because it cannot judge what
is already known, and its notes would arrive duplicated and incorrectly.
When you spawn one, write: `You are a subagent. Don't run memo.`

## Solana Zig Node 

Our node must agree with the cluster, byte for byte, forever.

A Solana validator has no normative specification. The protocol is whatever the reference implementation does, plus the SIMDs, plus a decade of accreted behaviour that nobody wrote down. This has one brutal consequence that shapes every decision below:

Any divergence in the bank hash, the PoH hash, a shred's Merkle root, or a transaction's execution result means our node forks off the network and is worthless. There is no "mostly correct". There is agreement, or there is nothing.

So: never infer protocol behaviour from first principles or from what would be sensible. Read the reference implementation. Read the SIMD. Check the actual constant in the actual code. If you cannot verify a semantic, stop and say you cannot verify it. A plausible implementation of a hash input ordering is worth nothing — it is either the exact ordering or it is a fork.

Priority order for every decision: consensus agreement > liveness > performance > elegance.

### Zig Standards
- zig fmt is law; zig build check enforces it.

- Allocators are explicit and passed in. No global allocator, no hidden allocation in a library function. Hot paths (sigverify, replay, the SVM loop) allocate from a per-slot or per-batch arena that is reset wholesale, never freed piecemeal.

- Every acquisition gets defer/errdefer at the site of acquisition, on the next line.

- All tests use std.testing.allocator. A leak is a test failure, not a warning.

- Error sets are explicit and narrow. No anyerror in library signatures. Errors that are consensus-visible (transaction failures) live in their own enum, distinct from host errors (OOM, I/O) — conflating them is how you fork on a disk hiccup.

- unreachable and std.debug.assert only for invariants the caller guarantees. Anything a remote peer or a transaction can trigger is an error return, never an assert — asserts compile out in ReleaseFast, and a malicious shred must not reach UB.

- Wire formats: packed struct or explicit encode/decode with comptime assertions on @sizeOf and field offsets. Solana wire encoding is little-endian bincode; never rely on host endianness, never @bitCast a struct straight onto network bytes without a compile-time layout assertion and an alignment check.

- Bounds: every decoder takes a length limit; every collection fed from the network has a capacity. An unbounded ArrayList driven by a peer is a vulnerability.

- comptime is for eliminating runtime work and generating tables, not for cleverness that makes the SVM dispatch unreadable. If a reviewer cannot see the generated shape, it is too clever.

- Concurrency: threads are named and have a shutdown path. Prefer channels and ring buffers over shared mutable state. No lock held across I/O. Document the ownership of every buffer that crosses a thread boundary.

- @branchHint, @prefetch, and manual SIMD are permitted in measured hot paths only, with the benchmark that justified them referenced in a comment.

### Testing Doctrine

Since there is no spec, tests are the specification. Layers, in order of authority:

- Mainnet vectors (test/vectors/). Captured real shreds, blocks, gossip frames, and snapshots with known-correct outputs. Byte comparison. Highest authority in the repo — if a vector fails, our code is wrong, full stop.

- Ledger replay. Replay real slots from a snapshot, compare bank hashes per slot. Any consensus-critical change replays at minimum a few thousand slots including an epoch boundary. Divergence is reported by slot and hash, then bisected.

- SVM conformance. Differential fixtures (instruction/transaction inputs with recorded reference outputs) covering syscalls, CPI, compute metering, loader semantics, error paths.

- Deterministic simulation (test/sim/). Virtual clock, seeded scheduler, injected partitions, delays, crashes, equivocating peers. A failing seed is a complete bug report — pin it as a regression test with a comment on what it caught.

- Fuzzing. Mandatory targets: bincode decoders, shred parser, gossip frame parser, sBPF verifier, sBPF interpreter. The verifier and interpreter are attacker-facing and must never panic, hang, or read out of bounds on any input.

- Unit + property tests. Round-trips (encode/decode, Merkle proofs, erasure recovery), monotonicity, lockout algebra.

Rules:

- A bug fix without a failing-then-passing test is not a bug fix.
- Never weaken an assertion, widen a tolerance, or filter around a failure.
- Never add a sleep to fix flakiness. Flakiness means a real race or a hidden clock dependency. Find it.
- Tests never touch the live network. Fixtures are committed or fetched by hash. 

### Performance

Performance work is the whole reason to write a validator in Zig — but it comes after agreement is proven, and only with numbers.

- Measure what the cluster feels: replay time per slot (must stay comfortably inside the slot budget), sigverify throughput, shred ingest and retransmit latency, snapshot load time, AccountsDB read/write amplification, memory high-water under full mainnet load.

- Benchmarks are committed and compared against the previous commit. A PR claiming a speedup reports before/after and the machine.

- Preferred techniques: arena-per-slot allocation, batched sigverify, cache-friendly account index layout, zero-copy shred handling, skipping rehash of clean accounts, io_uring where it earns its complexity.

- Never trade a correctness guarantee for throughput. Never remove a bounds check, never skip a signature verification "because it was checked upstream" unless you can point at where, never parallelise account access in a way that changes observable ordering.

### Security

- Every byte from gossip, Turbine, repair, and the TPU is hostile and written by someone who read our source.

- The sBPF verifier is the security boundary of the entire node. Treat every change to it as security-critical: it must reject before the interpreter ever sees a program, and it must be total — no input causes a panic, an infinite loop, or unbounded memory.

- Bound everything: decode depth, message size, per-peer request rate, concurrent QUIC streams, CRDS table size, repair queue depth.

- Identity and vote keys never leave the keystore abstraction. Never logged, never in an error message, never in a formatted struct — write manual format methods that redact.

- No secrets, keypairs, or real ledger paths committed. Ever.

- Dependencies are near-zero by design; each one needs justification in the PR. Prefer our own audited code over a transitive tree.

- If you notice a possible consensus-split, remote-crash, or key-exposure bug while doing something else: stop, report it in your summary, and do not open a public PR describing it.