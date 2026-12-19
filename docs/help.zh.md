# Vim 帮助说明

[English](help.md) | [中文](help.zh.md)

S2T.nvim 的 Vim 帮助文件位于 `doc/s2t.txt`。

## 打开帮助

- 执行 `:h s2t`

## 命令概览

- `:S2TRecord`：开始/停止录音并转写
- `:S2TTranscribeLast`：重新转写最近一次音频
- `:S2TCancel`：取消当前任务
- `:S2THistory`：打开历史列表
- `:S2TPolish`：执行 DeepSeek 处理流程
- `:S2TLogs`：查看日志列表
- `:S2TConfig`：打开凭证文件
- `:S2TTarget` / `:S2TTargetInfo` / `:S2TTargetClear`：为当前 Tabpage 绑定、查看或清除 cmux Agent 目标（需 `output.cmux.enabled = true`）
- `:S2TDoctor`：只读的 receiver/cmux 诊断
- `:S2TClaudeInstall` / `:S2TClaudeUpdate` / `:S2TClaudeRotate` / `:S2TClaudeUninstall`：管理用户级 Claude 接收端插件
- `:S2TPiInstall` / `:S2TPiUninstall` / `:S2TOmpInstall` / `:S2TOmpUninstall`：安装或停用/移除 Pi/OMP 接收扩展（需要 Go Hub）
- `:S2TDebugOn` / `:S2TDebugOff`：调试日志开关
- `:S2TTraceOn` / `:S2TTraceOff`：Trace 日志开关

## 确认窗口快捷键

- `<Enter>` / `<C-s>`：接受并贴入
- `y`：复制
- `q`：取消

完整标签帮助请查看 `doc/s2t.txt`。
