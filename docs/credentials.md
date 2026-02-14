# Credentials

[English](credentials.md) | [中文](credentials.zh.md)

This file documents the credentials JSON used by S2T.nvim.

## File location

Default path:

- macOS/Linux: `~/.local/share/nvim/s2t/credentials.json`

You can override the location via Lua config:

```lua
require("s2t").setup({
  paths = {
    credentials_file = "/absolute/path/to/credentials.json",
  },
})
```

## JSON format

Minimal (Doubao REST):

```json
{
  "doubao": {
    "apiKey": "YOUR_DOUBAO_API_KEY"
  }
}
```

With DeepSeek:

```json
{
  "doubao": {
    "apiKey": "YOUR_DOUBAO_API_KEY"
  },
  "deepseek": {
    "apiKey": "YOUR_DEEPSEEK_API_KEY",
    "model": "deepseek-coder",
    "baseUrl": "https://api.deepseek.com/v1"
  }
}
```

## Field meanings

- `doubao.apiKey`: Doubao REST API key. Used for ASR transcription.
- `deepseek.apiKey`: DeepSeek API key. Used for text polishing.
- `deepseek.model`: DeepSeek model name. Defaults to `deepseek-coder` if omitted.
- `deepseek.baseUrl`: DeepSeek API base URL. Defaults to `https://api.deepseek.com/v1` if omitted.

## Permissions

The credentials file should be readable only by you (recommended `0600`).
