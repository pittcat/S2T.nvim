# 凭证配置

[English](credentials.md) | [中文](credentials.zh.md)

本文档说明 S2T.nvim 使用的 `credentials.json` 格式。

## 文件位置

默认路径：

- macOS/Linux：`~/.local/share/nvim/s2t/credentials.json`

可以通过 Lua 配置覆盖路径：

```lua
require("s2t").setup({
  paths = {
    credentials_file = "/absolute/path/to/credentials.json",
  },
})
```

## JSON 格式

最小配置（仅 Doubao REST）：

```json
{
  "doubao": {
    "apiKey": "YOUR_DOUBAO_API_KEY"
  }
}
```

包含 DeepSeek：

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

## 字段说明

- `doubao.apiKey`：豆包 REST API 密钥，用于 ASR 转写。
- `deepseek.apiKey`：DeepSeek API 密钥，用于文本润色。
- `deepseek.model`：DeepSeek 模型名，省略时默认 `deepseek-coder`。
- `deepseek.baseUrl`：DeepSeek API 基础地址，省略时默认 `https://api.deepseek.com/v1`。

## 权限建议

建议仅本人可读（推荐 `0600`）。
