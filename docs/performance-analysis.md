# S2T.nvim Performance Analysis (English Overview)

[English](performance-analysis.md) | [中文](performance-analysis.zh.md)

This page is the English companion overview.
For the full benchmark-style deep dive, diagrams, and code-level analysis, see `performance-analysis.zh.md`.

## Scope

The analysis covers end-to-end latency from recording stop to final text output, including:

- WAV finalization and file stability checks
- Python bridge startup and dependency loading
- Doubao transport and segment scheduling
- DeepSeek post-processing
- History/log write path

## Primary Bottlenecks

- File-stability polling after recording stop may add avoidable delay.
- Python cold start and imports add startup overhead.
- Connection setup and segment pacing influence ASR completion time.
- Synchronous-looking UX points (confirmation flows, retries) increase perceived latency.

## Recommended Optimization Directions

1. Reduce record-to-transcribe handoff latency
2. Warm or pool bridge processes
3. Optimize segment size/sending cadence and receive polling strategy
4. Improve timeout/retry strategy to avoid long-tail stalls
5. Add profiling hooks for stage-by-stage observability

## Suggested KPIs

- `record_stop_to_transcribe_start_ms`
- `bridge_start_ms`
- `first_partial_asr_ms`
- `final_asr_ms`
- `deepseek_process_ms`
- `total_user_visible_latency_ms`

## Chinese Full Report

See `performance-analysis.zh.md` for:

- Detailed bottleneck breakdown
- Concrete code references
- Sequence and flow diagrams
- Module-level optimization proposals
