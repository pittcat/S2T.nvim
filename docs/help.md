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
- `:S2TDictionary`: manage term dictionary
- `:S2TLogs`: open logs list
- `:S2TConfig`: open credentials file
- `:S2TDebugOn` / `:S2TDebugOff`: debug log switch
- `:S2TTraceOn` / `:S2TTraceOff`: trace log switch

## Keybindings in Confirm Popup

- `<Enter>` / `<C-s>`: accept and paste
- `y`: copy
- `q`: cancel

For full tag-based help, read `doc/s2t.txt`.
