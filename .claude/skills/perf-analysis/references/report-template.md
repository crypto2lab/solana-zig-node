# Performance Report Template

Use this for full reports. For a quick triage answer, skip the template entirely — a verdict, the evidence, and the recommendation in a few sentences is the better deliverable, and wrapping three numbers in eight headers makes a report worse, not more thorough.

Two rules govern everything below:

1. **Findings and Analysis are separate sections.** Findings are what the instruments said. Analysis is what you think it means. A reader must be able to disagree with your reasoning while still trusting your data. Merging them is the most common way a performance report becomes unfalsifiable.
2. **Every number carries its provenance and its uncertainty.** How it was measured, over what window, across how many runs, with what spread. A number without an error bar invites decisions it can't support.

---

## Template

```markdown
# Performance Analysis: <target> — <date>

## Summary

<Three to five sentences. What was investigated, what was found, what should be
done. Someone who reads only this should be able to act correctly. Lead with the
conclusion, not the methodology.>

**Verdict:** <CPU-bound (compute) | CPU-bound (stalled) | Off-CPU / blocking |
Memory growth | Memory leak | Fragmentation | I/O-bound | Not reproduced>

## Question and scope

- **Symptom investigated:** <quantified — "p99 slot replay 610 ms vs. 400 ms budget">
- **Workload:** <exact workload, how it was driven, how long>
- **Success criterion:** <the target, or "identify top 3 contributors">
- **Comparison baseline:** <build/commit, or "none — absolute measurement">
- **Out of scope:** <what was deliberately not investigated>

## Environment

| | |
|---|---|
| Kernel | |
| CPU | <model, cores, threads, base/boost, NUMA nodes> |
| Memory | <total, THP setting> |
| Governor | |
| Container / cgroup limits | |
| Build | <compiler version, optimize mode, CPU target, frame pointers, strip> |
| Tooling | <perf version; note if PMU unavailable> |

## Method

<What was run, in order. Sampling rate, durations, number of repeats, whether
A/B runs were interleaved, warm-up discarded. Enough that someone else can
reproduce it exactly.>

## Findings

### Resource utilization

| Metric | Value | Notes |
|---|---|---|
| CPU utilization | | <vs. available cores> |
| IPC | | |
| Branch miss rate | | |
| LLC miss rate | | |
| Frontend / backend stalls | | |
| Context switches (vol/invol) /s | | |
| VmRSS / VmHWM | | |
| Minor / major faults per s | | |

<Note explicitly any counter that was unavailable and why.>

### CPU profile

<Top stacks by share of samples, with the denominator stated. Include the total
sample count — it is the error bar.>

| Rank | Symbol / stack | % of samples | Self % | Notes |
|---|---|---|---|---|

Total samples: <N> over <duration> at <rate> Hz across <threads> threads.

<Attach or link the flamegraph SVG.>

### Memory profile

<RSS over time — describe the shape and give the slope if it's growing.
Application-level live bytes vs. kernel RSS. Per-subsystem breakdown if
instrumented. Peak and what event caused it.>

### Off-CPU / blocking

<Only if relevant. Syscall time table, wchan distribution, lock contention
evidence.>

### Per-stage timing (latency-budgeted systems)

| Stage | Budget | p50 | p90 | p99 | max | % over budget |
|---|---|---|---|---|---|---|

## Analysis

<Your interpretation, clearly labeled as interpretation. For each significant
finding: what is causing it, what the mechanism is, and what evidence supports
that mechanism over the alternatives you considered. Name the alternatives you
ruled out and why — a report that considered only one hypothesis is a report
that found the first hypothesis.>

## Recommendations

Ranked by expected win ÷ effort.

### 1. <Action>

- **Rationale:** <which finding this addresses>
- **Estimated ceiling:** <the most this can possibly gain, from the measured share>
- **Effort / risk:** <rough size, what could break>
- **How to verify:** <the specific measurement that will confirm it worked>

### 2. …

<Include anything considered and rejected, with the reason. This saves the next
person from re-proposing it.>

## Limitations and open questions

<What could not be measured and why: no PMU on this instance, missing symbols in
<lib>, workload not fully reproducible, single run for <measurement>. What would
need to happen to close each gap. This section is not an admission of weakness —
it is what makes the rest of the report safe to act on.>

## Appendix

<Raw command lines, full perf stat output, links to perf.data / folded stacks /
SVGs, the mem_watch CSV.>
```

---

## Quality checklist

Before delivering, verify:

- [ ] Every percentage has a stated denominator.
- [ ] Every headline number has a spread or repeat count behind it.
- [ ] Findings contain no interpretation; Analysis contains no new data.
- [ ] Each recommendation has an estimated ceiling — no unbounded "this will help".
- [ ] Alternative explanations were considered and the rejection is stated.
- [ ] Anything that couldn't be measured is written down.
- [ ] Build mode and CPU targeting are stated (a `Debug`-build profile is labeled as such, loudly).
- [ ] A/B comparisons state that runs were interleaved and on identical inputs.
- [ ] Latency claims lead with the distribution, not the mean.
- [ ] Someone could reproduce the measurements from the Method section alone.