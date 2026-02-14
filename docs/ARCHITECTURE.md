# S2T.nvim Architecture (English Overview)

[English](ARCHITECTURE.md) | [中文](ARCHITECTURE.zh.md)

This page is the English companion overview.
For full technical details, diagrams, and implementation notes, read `ARCHITECTURE.zh.md`.

## Project Summary

S2T.nvim is a Neovim speech-to-text plugin with these core capabilities:

- Record audio with SoX
- Transcribe speech through Doubao SeedASR
- Optionally polish/rewrite/translate with DeepSeek
- Manage history and term dictionary
- Provide popup/fzf-based interactive UI

## Layered Architecture

- UI layer: Neovim commands, `fzf-lua`, `nui.nvim`, notifications
- Core layer: orchestration, state/session management, async jobs, config, health checks
- Business layer: recorder, Doubao client, DeepSeek client, history store, text cleanup and term rules
- Bridge layer: Python process for HTTP/WebSocket interaction and audio data handling
- Storage layer: config/credentials/history/log files and optional audio artifacts

## Main Runtime Flow

1. User triggers `:S2TRecord`.
2. Orchestrator starts/stops SoX recording.
3. Recorded WAV is stabilized and sent to the Doubao bridge.
4. Partial/final ASR results are collected.
5. User confirms paste/copy (or runs polish flow).
6. History and logs are persisted.

## Design Principles

- Non-blocking async tasks to avoid UI freeze
- Per-tabpage session isolation
- Cursor/origin tracking for reliable async insertion
- Graceful degradation when optional UI dependencies are missing

## Module Map

- Core: `lua/s2t/core/`
- Providers/services: `lua/s2t/providers/`, `lua/s2t/bridge/`
- UI logic: `lua/s2t/ui/`
- State/data: `lua/s2t/storage/`
- Help docs: `doc/`

## Chinese Full Document

See `ARCHITECTURE.zh.md` for:

- Detailed module-by-module walkthrough
- Data flow diagrams and sequence diagrams
- UI component architecture
- File layout and storage model
- Error handling strategy
- Extension and optimization guidance
