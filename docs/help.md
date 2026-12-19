# Vim Help Guide

[English](help.md) | [中文](help.zh.md)

S2T.nvim keeps the Vim help file at `doc/s2t.txt`.

## Open Help

- Run `:h s2t`

## Command Summary

- `:S2TRecord`: start/stop recording and transcribe
- `:S2TTranscribeLast`: retranscribe last audio file
- `:S2TCancel`: cancel active tasks
- `:S2THistory`: open history list
- `:S2TPolish`: run DeepSeek processing flow
- `:S2TLogs`: open logs list
- `:S2TConfig`: open credentials file
- `:S2TTarget` / `:S2TTargetInfo` / `:S2TTargetClear`: bind, inspect, or clear a cmux Agent target for the current tabpage (requires `output.cmux.enabled = true`)
- `:S2TDoctor`: read-only receiver/cmux diagnostics
- `:S2TClaudeInstall` / `:S2TClaudeUpdate` / `:S2TClaudeRotate` / `:S2TClaudeUninstall`: manage the user-scope Claude receiver plugin
- `:S2TPiInstall` / `:S2TPiUninstall` / `:S2TOmpInstall` / `:S2TOmpUninstall`: install or disable/remove Pi/OMP receiver extensions (Go hub)
- `:S2TDebugOn` / `:S2TDebugOff`: debug log switch
- `:S2TTraceOn` / `:S2TTraceOff`: trace log switch

## Keybindings in Confirm Popup

- `<Enter>` / `<C-s>`: accept and paste
- `y`: copy
- `q`: cancel

For full tag-based help, read `doc/s2t.txt`.
