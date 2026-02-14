# S2T.nvim

[English](README.md) | [中文](README.zh.md)

One-key speech workflow in Neovim: record with SoX, transcribe with Doubao ASR (Python bridge), optionally polish with DeepSeek, and manage history/dictionary/logs with fzf-lua plus floating UI with nui.nvim.

## Dependencies

- Required: `sox`, `python3`, `curl`
- Recommended Neovim plugins:
  - `ibhagwan/fzf-lua` (history/dictionary/log UI)
  - `MunifTanjim/nui.nvim` (record/progress/compare popups)
  - `rcarriga/nvim-notify` (optional richer notifications)

## Installation (lazy.nvim)

```lua
{
  "pittcat/S2T.nvim",
  dependencies = {
    "ibhagwan/fzf-lua",
    "MunifTanjim/nui.nvim",
    "rcarriga/nvim-notify",
  },
  config = function()
    require("s2t").setup({
      -- optional overrides
    })
  end,
}
```

## Quick Start

1. Run `:S2TConfig` to open `stdpath('data')/s2t/credentials.json` (template is auto-created on first run with `0600` mode).
2. Run `:S2TRecord` to start recording, run `:S2TRecord` again to stop and transcribe.
3. Confirm result in popup: `Enter` paste, `y` copy, `q` cancel.
4. Run `:S2THistory` for searchable history list.
5. Run `:S2TPolish` to process selection/current line/latest transcription with DeepSeek.

## Commands

- `:S2TRecord`: start/stop recording and transcribe
- `:S2TTranscribeLast`: retranscribe last audio file
- `:S2TCancel`: cancel recording/transcription/DeepSeek task
- `:S2THistory`: history list (`Enter` insert, `ctrl-y` copy, `ctrl-r` retranscribe, `ctrl-d` delete, `ctrl-p` DeepSeek)
- `:S2TPolish`: DeepSeek `vibe coding` workflow with compare confirmation
- `:S2TDictionary`: term dictionary management (`ctrl-a` add, `ctrl-e` edit, `ctrl-d` delete)
- `:S2TLogs`: view logs
- `:S2TDebugOn` / `:S2TDebugOff`: debug log switch (flag: `/tmp/speech-to-text-debug.flag`)
- `:S2TTraceOn` / `:S2TTraceOff`: trace log switch (flag: `/tmp/speech-to-text-trace.flag`)

## Environment Variables (Optional)

- `S2T_DOUBAO_API_KEY` (new REST API)
- `S2T_DOUBAO_APP_KEY` / `S2T_DOUBAO_ACCESS_KEY` (legacy WebSocket compatibility)
- `S2T_DOUBAO_SECRET_KEY` (currently unused; kept for speech2text config alignment)
- `S2T_DEEPSEEK_API_KEY` / `S2T_DEEPSEEK_BASE_URL` / `S2T_DEEPSEEK_MODEL`

## credentials.json Format

Template in repository: `credentials.example.json` (never commit real keys).

```json
{
  "doubao": { "apiKey": "..." },
  "deepseek": { "apiKey": "...", "model": "deepseek-coder", "baseUrl": "https://api.deepseek.com/v1" }
}
```

## Documentation

- English index: `docs/README.md`
- Chinese index: `docs/README.zh.md`
- Vim help: `doc/s2t.txt` (English tags), `docs/help.md` (English guide), `docs/help.zh.md` (中文指南)

## Troubleshooting

- Run `:checkhealth s2t`
- On macOS microphone failures: grant mic permission to Terminal/iTerm/Neovim in System Settings
- Log file: `stdpath('data')/s2t/logs/s2t.log`
  - File is overwritten on first write in each session for cleaner debugging
