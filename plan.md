# S2T.nvim 插件计划书（基于本仓库 Raycast 方案）

## 0. 开发参考资料

### 0.1 插件开发模板

**base.nvim** - `/Users/pittcat/Dev/lua/base.nvim/`

这是一个标准的 Neovim 插件开发模板，提供了完整的项目结构和最佳实践：

- **项目结构**：
  ```
  base.nvim/
  ├── plugin/base.lua              # 插件入口
  ├── lua/base/
  │   ├── init.lua                 # 主模块入口
  │   ├── config.lua               # 配置管理
  │   ├── health.lua               # 健康检查
  │   ├── log.lua                  # 日志系统
  │   ├── logger.lua               # 日志工具
  │   └── types.lua                # 类型定义
  ├── spec/                        # 单元测试
  │   ├── base_spec.lua
  │   └── log_spec.lua
  ├── docs/                        # 文档
  │   ├── architecture.md
  │   └── plugin-development-tutorial.md
  ├── doc/base.txt                 # Vim 帮助文档
  └── base.nvim-scm-1.rockspec     # LuaRocks 配置
  ```

- **关键特性**：
  - ✅ 使用 lazy.nvim 作为包管理器
  - ✅ 集成 lazydev.nvim 提供 LSP 支持
  - ✅ 使用 busted + nlua 进行单元测试
  - ✅ GitHub Actions CI/CD 自动化测试
  - ✅ 支持 LuaRocks 发布
  - ✅ 完整的 health check 实现
  - ✅ 结构化日志系统

- **可复用的设计模式**：
  - 配置管理：`config.lua` 提供了配置验证、合并、默认值处理
  - 日志系统：`log.lua` 和 `logger.lua` 提供分级日志和调试支持
  - 健康检查：`health.lua` 提供依赖检查和诊断信息
  - 测试框架：`spec/` 目录展示了如何编写单元测试

### 0.2 UI 库源码参考

**nui.nvim** - `~/.vim/plugged/nui.nvim/`

功能强大的 Neovim UI 组件库，提供浮窗、输入框、菜单等组件：

- **核心组件**：
  - `Popup`：浮窗组件（用于录音状态、转写进度显示）
  - `Input`：输入框组件（用于配置向导）
  - `Split`：分割窗口组件（用于结果对比显示）
  - `Menu`：菜单组件（可选）
  - `Layout`：布局管理器

- **使用场景**：
  - 录音状态实时显示浮窗
  - 转写进度实时更新
  - 配置输入对话框
  - 原文与润色结果对比窗口

**fzf-lua** - `~/.vim/plugged/fzf-lua/`

基于 fzf 的 Lua 实现，提供快速模糊搜索和选择器：

- **核心功能**：
  - 模糊搜索
  - 实时预览
  - 自定义 actions
  - 多选支持
  - 语法高亮预览

- **使用场景**：
  - 历史记录列表与搜索
  - 自定义提示词选择
  - 任务类型选择
  - 术语词典管理
  - 日志查看

### 0.3 Raycast 方案源码

**speech2text** - `/Users/pittcat/Dev/Web/speech2text/`

这是当前正在运行的 Raycast 扩展，包含完整的业务逻辑实现：

- **核心功能实现**（需要迁移到 S2T.nvim）：
  ```
  src/
  ├── constants.ts                  # 录音参数、API 端点等常量
  ├── types.ts                      # TypeScript 类型定义
  ├── hooks/
  │   └── useAudioRecorder.ts       # Sox 录音业务逻辑
  ├── utils/
  │   ├── audio.ts                  # 音频处理（WAV/PCM）
  │   ├── history.ts                # 历史记录管理
  │   ├── logger.ts                 # 日志系统
  │   ├── formatting.ts             # 文本格式化
  │   ├── prompt-manager.ts         # 提示词管理
  │   ├── config.ts                 # 配置管理
  │   ├── programming-terms-corrector.ts   # 编程术语纠错
  │   ├── programming-dictionary.ts        # 自定义术语词典
  │   └── ai/
  │       ├── transcription.ts      # 转写服务协调器
  │       ├── doubao-client.ts      # Doubao WebSocket 客户端
  │       └── deepseek-client.ts    # DeepSeek REST 客户端
  └── ...
  ```

- **关键设计要点**：
  - **录音**：16kHz/16bit/mono WAV，使用 Sox
  - **Doubao ASR**：WebSocket 二进制协议 + GZIP 压缩
  - **DeepSeek 润色**：OpenAI 兼容 API + 重试策略
  - **编程术语纠错**：预定义映射 + 自定义词典
  - **历史管理**：JSON 文件持久化 + 统计信息
  - **调试模式**：`/tmp/speech-to-text-debug.flag` 控制

- **可直接移植的模块**：
  - `constants.ts` → `lua/s2t/constants.lua`（录音参数、API 配置）
  - `types.ts` → `lua/s2t/types.lua`（数据结构定义）
  - `utils/ai/doubao-client.ts` → `lua/s2t/ai/doubao.lua`（协议实现）
  - `utils/ai/deepseek-client.ts` → `lua/s2t/ai/deepseek.lua`（REST 客户端）
  - `utils/programming-terms-corrector.ts` → `lua/s2t/text/terms.lua`（术语纠错）
  - `utils/formatting.ts` → `lua/s2t/text/sanitize.lua`（文本清理）

### 0.4 开发策略

基于以上参考资料，开发 S2T.nvim 的推荐策略：

1. **项目脚手架**：使用 base.nvim 的结构作为起点
   - 复制目录结构和配置文件
   - 保留测试框架、CI/CD、文档模板
   - 修改模块名为 `s2t`

2. **UI 实现**：参考 nui.nvim 和 fzf-lua 的示例
   - 先实现基础浮窗（录音状态、进度显示）
   - 再实现 fzf-lua 集成（历史列表、选择器）
   - 最后完善交互（对比窗口、输入框）

3. **业务逻辑迁移**：从 Raycast 方案移植核心功能
   - **阶段1**：录音 + Doubao 转写（bridge 适配器优先）
   - **阶段2**：DeepSeek 润色 + 提示词管理
   - **阶段3**：编程术语纠错 + 自定义词典
   - **阶段4**：优化（native 适配器、性能调优）

4. **代码复用原则**：
   - 协议和数据结构尽量保持一致，降低移植成本
   - 复杂的 WebSocket/GZIP 逻辑优先用 bridge 适配器（复用 TS 实现）
   - 简单的 REST API 和文件操作用纯 Lua 实现

---

## 1. 当前项目（Raycast 版）结构说明

本仓库目前是一个 Raycast 扩展，核心能力：Sox 录音 + Doubao 语音识别（WebSocket 二进制协议）+ DeepSeek 文本润色（OpenAI 兼容 REST）+ 历史/日志/提示词/编程术语纠错。

### 1.1 目录结构（关键文件）

```
assets/                      图标与静态资源
src/
  record-transcription.tsx   主录音/转写 UI
  transcription-history.tsx  历史记录管理 UI
  view-logs.tsx              调试日志查看 UI
  menu-bar-status.tsx        菜单栏状态/快捷入口

  hooks/
    useAudioRecorder.ts      Sox 录音业务逻辑（启动/停止/计时/路径）

  utils/
    audio.ts                 音频工具（WAV/PCM 处理、文件操作等）
    history.ts               历史记录（JSON 文件持久化、统计、导出）
    logger.ts                日志（/tmp debug 模式、分级、结构化）
    formatting.ts            文本格式化/清理（含 vibe coding 清理）
    prompt-manager.ts        提示词管理（预设 + 自定义持久化）
    config.ts                API 凭证读写与合并（Raycast prefs + 本地）
    background-task.ts       后台任务状态文件（用于跨会话可观测）
    sound-notification.ts    声音提示
    programming-terms-corrector.ts  编程术语纠错（映射、检测、替换）
    programming-dictionary.ts       自定义术语词典（JSON 持久化）

    ai/
      transcription.ts        转写服务协调器（进度/partial/final、超时）
      doubao-client.ts        Doubao WebSocket 客户端（二进制帧/GZIP/JSON）
      deepseek-client.ts      DeepSeek 文本处理（任务、重试、长度约束）

  types.ts                   共享类型（偏好/结果/历史项/润色任务等）
  constants.ts               常量（录音参数、路径、预设提示词等）
```

### 1.2 现有"与大模型交互"的方案要点（用于迁移）

- **录音**：Sox 录制 16kHz / 16bit / mono WAV（见 `src/constants.ts`、`src/hooks/useAudioRecorder.ts`）。
- **ASR（Doubao）**：`wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async`，自定义二进制协议，GZIP 压缩，支持 partial 与 final（见 `src/utils/ai/doubao-client.ts`、`src/utils/ai/transcription.ts`）。
- **文本处理（DeepSeek）**：OpenAI 兼容 POST `/chat/completions`；包含：
  - 任务类型（润色/改写/纠错/翻译/扩写/缩写/学术润色/vibe coding）
  - 编程术语纠错/清理（在部分任务中预处理；输出还会做二次清理）
  - 长度约束与重试（避免"纠错/润色"扩写）（见 `src/utils/ai/deepseek-client.ts`）。
- **提示词**：预设模板 + 自定义提示词持久化（见 `src/utils/prompt-manager.ts`）。
- **历史/日志**：JSON 文件持久化 + debug flag 文件控制日志落盘（见 `src/utils/history.ts`、`src/utils/logger.ts`）。

---

## 2. S2T.nvim 插件目标与范围（对齐本仓库能力）

### 2.1 MVP（第一版可用）

- Neovim 内部一键录音（Sox）并转写为文本（Doubao），结果可：
  - 插入到光标处 / 替换选区
  - 复制到剪贴板或寄存器
  - 保存到历史记录
- **fzf-lua UI**：
  - 查看历史、搜索、预览
  - 对历史项执行"复制/插入/润色/重新转写/删除"
- **nui.nvim UI**：
  - 录音状态实时显示（倒计时、波形可选）
  - 转写进度浮窗（partial results 实时更新）
  - 配置向导输入框
  - 结果对比窗口
- 基础配置（API key、语言、输出方式、音频保存策略）
- 日志与调试开关（便于定位录音/网络问题）

### 2.2 迭代增强（逐步对齐 Raycast 版）

- DeepSeek 润色/纠错/翻译/vibe coding（含长度约束重试）
- 自定义提示词管理（fzf-lua 管理：新增/编辑/删除）
- 编程术语纠错 + 自定义词典（fzf-lua 管理：新增/编辑/删除）
- 更好的实时体验：录音中/发送中实时显示 partial（nui.nvim 浮窗/状态栏）
- 轻量通知系统（nvim-notify，可选依赖）

---

## 3. S2T.nvim 插件总体架构（沿用"分层方案"，用 Lua 实现）

### 3.1 分层与模块边界

```
┌─────────────────────────────────────────────────────────────┐
│                        UI 层 (Lua)                          │
│  ┌──────────────────┐  ┌──────────────────────────────────┐ │
│  │   fzf-lua        │  │         nui.nvim                 │ │
│  │  - 历史列表      │  │  - 录音状态浮窗                  │ │
│  │  - 提示词选择    │  │  - 转写进度显示                  │ │
│  │  - 词典管理      │  │  - 配置输入框                    │ │
│  │  - 日志查看      │  │  - 结果对比窗口                  │ │
│  │  - 搜索/预览     │  │  - 确认对话框                    │ │
│  └──────────────────┘  └──────────────────────────────────┘ │
│  ┌──────────────────────────────────────────────────────┐   │
│  │   nvim-notify (可选)                                  │   │
│  │  - 录音/转写通知  - 成功/失败提示                      │   │
│  └──────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────┘
                              ↓
┌─────────────────────────────────────────────────────────────┐
│                   业务编排层 (Lua)                          │
│  core/orchestrator.lua: 录音→转写→润色 总调度              │
│  core/jobs.lua: 异步任务管理、取消、超时                    │
└─────────────────────────────────────────────────────────────┘
                              ↓
┌─────────────────────────────────────────────────────────────┐
│                   功能模块层 (Lua)                          │
│  ┌───────────────┐  ┌──────────────┐  ┌─────────────────┐  │
│  │  audio/       │  │    ai/       │  │    store/       │  │
│  │  - recorder   │  │  - doubao    │  │  - history      │  │
│  │  - convert    │  │  - deepseek  │  │  - dictionary   │  │
│  └───────────────┘  │  - prompts   │  └─────────────────┘  │
│                     └──────────────┘                        │
│  ┌───────────────┐  ┌──────────────────────────────────┐   │
│  │  text/        │  │         util/                    │   │
│  │  - terms      │  │  - fs  - log  - json  - time     │   │
│  │  - sanitize   │  └──────────────────────────────────┘   │
│  └───────────────┘                                          │
└─────────────────────────────────────────────────────────────┘
                              ↓
┌─────────────────────────────────────────────────────────────┐
│                   底层适配层                                │
│  Sox (录音) │ curl/plenary (HTTP) │ bridge/native (Doubao) │
└─────────────────────────────────────────────────────────────┘
```

### 3.2 关键设计原则

1. **交互逻辑在 Lua**：录音状态机、任务编排、重试策略、fzf-lua actions、结果落盘/回写 buffer 全部由 Lua 控制。
2. **UI 分层清晰**：
   - **fzf-lua**：处理所有"列表+搜索+选择"场景
   - **nui.nvim**：处理"浮窗+输入+实时状态"场景
   - **nvim-notify**：轻量级通知，不打断工作流
3. **协议/工具尽量复用现有方案**：录音参数、任务类型、提示词模板、术语纠错策略、历史结构与字段保持一致，降低迁移成本。
4. **可替换的"传输实现"**：Doubao WebSocket + GZIP 在 Neovim Lua 环境是高风险点，设计为可插拔：
   - `adapter = "native"`：纯 Lua 方案（需要额外依赖时给出安装路径）
   - `adapter = "bridge"`：外部桥接（node/python/独立二进制）兜底，保证可用性

---

## 4. 计划中的插件目录结构（Lua）

以独立 S2T.nvim 插件为目标（可先在本仓库内新建 `nvim/` 目录开发，成熟后拆分仓库）。

```
nvim/
  plugin/
    s2t.vim         插件自动加载入口（或 .lua）

  lua/
    s2t/
      init.lua              入口：setup()、默认配置、依赖检查
      commands.lua          :S2T* 命令注册
      
      ui/
        fzf.lua             fzf-lua 集成（历史/任务/提示词/词典列表）
        nui.lua             nui.nvim 集成（浮窗/输入框/对比窗口）
        notify.lua          nvim-notify 集成（可选）
      
      core/
        orchestrator.lua    录音→转写→（可选）润色 的总编排
        jobs.lua            异步任务与取消（vim.system/vim.loop）
      
      audio/
        recorder.lua        Sox 录音启动/停止、路径、权限提示
        convert.lua         WAV→PCM（优先用 sox 转 raw，避免 Lua 解析）
      
      ai/
        doubao.lua          Doubao 客户端接口（native/bridge 适配层）
        deepseek.lua        DeepSeek REST（curl/plenary）+ 重试策略
        prompts.lua         预设提示词 + 自定义提示词存储
      
      store/
        history.lua         历史记录 JSON 存储、查询、统计
        dictionary.lua      自定义术语词典 JSON 存储、查询
      
      text/
        terms.lua           编程术语纠错与检测（移植 TS 逻辑）
        sanitize.lua        vibe coding 清理（移植 TS 逻辑）
      
      util/
        fs.lua              stdpath、读写 JSON、原子写入
        log.lua             日志（可对齐 /tmp flag 方案）
        json.lua            JSON 编解码封装（vim.json）
        time.lua            计时器与超时工具
      
      config/
        defaults.lua        默认配置项
        schema.lua          配置校验
```

### 4.1 插件依赖声明

```lua
-- 使用 lazy.nvim 示例
{
  'yourname/S2T.nvim',
  dependencies = {
    'ibhagwan/fzf-lua',        -- 必需：历史列表、选择器
    'MunifTanjim/nui.nvim',    -- 必需：浮窗、输入框
    'rcarriga/nvim-notify',    -- 可选：通知系统
  },
  config = function()
    require('s2t').setup({
      -- 配置项
    })
  end
}
```

---

## 5. 交互细节（S2T.nvim + fzf-lua + nui.nvim）

### 5.1 命令与默认按键（建议）

| 命令 | 功能 | UI 组件 |
|------|------|---------|
| `:S2TRecord` | 开始/停止录音（同一命令切换状态） | nui.nvim 浮窗显示状态 |
| `:S2TTranscribeLast` | 对最近一次音频重新转写 | nui.nvim 进度显示 |
| `:S2TPolish` | 对当前选区/当前行/最近转写结果进行润色 | fzf-lua 选择任务 → nui.nvim 对比结果 |
| `:S2THistory` | 打开历史列表 | fzf-lua |
| `:S2TPrompts` | 管理自定义提示词 | fzf-lua |
| `:S2TDictionary` | 管理自定义术语词典 | fzf-lua |
| `:S2TLogs` | 打开日志/最近错误 | fzf-lua |
| `:S2TConfig` | 配置向导（输入/校验/保存） | nui.nvim 输入框 |

按键映射交给用户在 `setup()` 中配置，插件仅提供命令与可组合 API。

### 5.2 fzf-lua：历史列表与 actions

#### 历史条目展示建议（每行）：
```
2024-01-15 14:30  [润色] 优化代码注释  (Doubao/DeepSeek, 15.3s)
2024-01-15 14:25  [原始] 实现用户登录功能  (Doubao, 8.2s)
```

#### 预览区：
- 完整文本
- metadata（language、duration、provider/model、task type）
- 是否存在音频文件路径（可选显示）

#### 建议 actions：
| 按键 | 操作 | 说明 |
|------|------|------|
| `Enter` | 插入到光标处 | 默认行为 |
| `Ctrl-y` | 复制到系统剪贴板 | 或指定寄存器 |
| `Ctrl-p` | 执行润色 | 选择任务 → 选择提示词 → 预览结果 |
| `Ctrl-r` | 重新转写 | 可修改语言/提示词/术语设置 |
| `Ctrl-d` | 删除 | 含关联音频清理 |
| `Ctrl-v` | 垂直分割预览 | 查看完整内容 |

#### 实现示例：

```lua
-- lua/s2t/ui/fzf.lua
local fzf = require('fzf-lua')

function M.show_history()
  local history = require('s2t.store.history')
  local items = history.get_all()
  
  fzf.fzf_exec(function(fzf_cb)
    for _, item in ipairs(items) do
      local line = string.format(
        "%s  [%s] %s  (%s, %.1fs)",
        item.timestamp,
        item.task_type or "原始",
        item.title or item.text:sub(1, 30),
        item.provider,
        item.duration or 0
      )
      fzf_cb(line, function() return item end)
    end
    fzf_cb()
  end, {
    prompt = 'Transcription History> ',
    preview = function(selected)
      local item = selected[1]()
      return table.concat({
        "文本: " .. item.text,
        "",
        "时间: " .. item.timestamp,
        "语言: " .. (item.language or "auto"),
        "模型: " .. item.provider .. "/" .. (item.model or "default"),
        item.audio_path and ("音频: " .. item.audio_path) or ""
      }, "\n")
    end,
    actions = {
      ['default'] = function(selected)
        local item = selected[1]()
        vim.api.nvim_put({item.text}, 'c', true, true)
      end,
      ['ctrl-y'] = function(selected)
        local item = selected[1]()
        vim.fn.setreg('+', item.text)
        require('s2t.ui.notify').info("已复制到剪贴板")
      end,
      ['ctrl-p'] = function(selected)
        local item = selected[1]()
        M.select_polish_task(item)
      end,
      ['ctrl-r'] = function(selected)
        local item = selected[1]()
        require('s2t.core.orchestrator').re_transcribe(item)
      end,
      ['ctrl-d'] = function(selected)
        local item = selected[1]()
        M.confirm_delete(item)
      end,
    }
  })
end

function M.select_polish_task(item)
  local tasks = {
    'polish', 'correct', 'translate', 'vibe_coding',
    'expand', 'summarize', 'academic'
  }
  
  fzf.fzf_exec(tasks, {
    prompt = 'Select Task> ',
    actions = {
      ['default'] = function(selected)
        M.select_prompt(item, selected[1])
      end
    }
  })
end
```

### 5.3 nui.nvim：实时状态与交互

#### 录音状态浮窗：

```lua
-- lua/s2t/ui/nui.lua
local Popup = require('nui.popup')
local event = require('nui.utils.autocmd').event

function M.show_recording_status()
  local popup = Popup({
    position = "50%",
    size = {
      width = 50,
      height = 8,
    },
    border = {
      style = "rounded",
      text = {
        top = " 🎙️  Recording ",
        top_align = "center",
      },
    },
    win_options = {
      winblend = 10,
    },
  })
  
  popup:mount()
  
  -- 实时更新
  local lines = {
    "",
    "  Status: Recording...",
    "  Duration: 0.0s",
    "  Size: 0 KB",
    "",
    "  Press <C-c> to stop",
    "",
  }
  
  vim.api.nvim_buf_set_lines(popup.bufnr, 0, -1, false, lines)
  
  -- 定时器更新时长
  local timer = vim.loop.new_timer()
  local elapsed = 0
  timer:start(0, 100, vim.schedule_wrap(function()
    elapsed = elapsed + 0.1
    lines[3] = string.format("  Duration: %.1fs", elapsed)
    vim.api.nvim_buf_set_lines(popup.bufnr, 2, 3, false, {lines[3]})
  end))
  
  popup:on(event.BufLeave, function()
    timer:stop()
    timer:close()
    popup:unmount()
  end)
  
  return popup
end
```

#### 转写进度浮窗（partial results）：

```lua
function M.show_transcription_progress()
  local popup = Popup({
    position = "50%",
    size = {
      width = 60,
      height = 12,
    },
    border = {
      style = "rounded",
      text = {
        top = " ✨ Transcribing ",
        top_align = "center",
      },
    },
  })
  
  popup:mount()
  
  return {
    update_partial = function(text)
      local lines = vim.split(text, "\n")
      table.insert(lines, 1, "")
      table.insert(lines, 1, "Partial Result:")
      vim.api.nvim_buf_set_lines(popup.bufnr, 0, -1, false, lines)
    end,
    
    update_final = function(text)
      local lines = vim.split(text, "\n")
      table.insert(lines, 1, "")
      table.insert(lines, 1, "✓ Final Result:")
      vim.api.nvim_buf_set_lines(popup.bufnr, 0, -1, false, lines)
      
      -- 2秒后自动关闭
      vim.defer_fn(function()
        popup:unmount()
      end, 2000)
    end,
    
    close = function()
      popup:unmount()
    end
  }
end
```

#### 配置向导：

```lua
local Input = require('nui.input')

function M.config_wizard()
  local steps = {
    { key = 'doubao_app_key', prompt = 'Doubao App Key: ' },
    { key = 'doubao_access_token', prompt = 'Doubao Access Token: ' },
    { key = 'deepseek_api_key', prompt = 'DeepSeek API Key: ' },
  }
  
  local config = {}
  local current = 1
  
  local function next_step()
    if current > #steps then
      -- 保存配置
      require('s2t.config').save(config)
      require('s2t.ui.notify').success("配置已保存")
      return
    end
    
    local step = steps[current]
    local input = Input({
      position = "50%",
      size = { width = 60 },
      border = {
        style = "rounded",
        text = { top = " Configuration ", top_align = "center" },
      },
    }, {
      prompt = step.prompt,
      on_submit = function(value)
        config[step.key] = value
        current = current + 1
        next_step()
      end,
    })
    
    input:mount()
  end
  
  next_step()
end
```

#### 结果对比窗口：

```lua
local Split = require('nui.split')

function M.show_comparison(original, polished, task_type)
  local split = Split({
    relative = "editor",
    position = "right",
    size = "50%",
  })
  
  split:mount()
  
  -- 左侧：原文
  local lines = {
    "=== Original ===",
    "",
  }
  vim.list_extend(lines, vim.split(original, "\n"))
  
  lines[#lines + 1] = ""
  lines[#lines + 1] = "=== Polished (" .. task_type .. ") ==="
  lines[#lines + 1] = ""
  vim.list_extend(lines, vim.split(polished, "\n"))
  
  vim.api.nvim_buf_set_lines(split.bufnr, 0, -1, false, lines)
  vim.api.nvim_buf_set_option(split.bufnr, 'modifiable', false)
  
  -- 按键绑定
  vim.api.nvim_buf_set_keymap(split.bufnr, 'n', 'q', '', {
    callback = function()
      split:unmount()
    end
  })
  
  vim.api.nvim_buf_set_keymap(split.bufnr, 'n', '<CR>', '', {
    callback = function()
      vim.api.nvim_put(vim.split(polished, "\n"), 'c', true, true)
      split:unmount()
      require('s2t.ui.notify').success("已插入润色后的文本")
    end
  })
end
```

### 5.4 nvim-notify：轻量通知

```lua
-- lua/s2t/ui/notify.lua
local notify_available, notify = pcall(require, 'notify')

function M.info(msg)
  if notify_available then
    notify(msg, vim.log.levels.INFO, { title = "S2T" })
  else
    vim.notify("[S2T]" .. msg, vim.log.levels.INFO)
  end
end

function M.success(msg)
  if notify_available then
    notify(msg, vim.log.levels.INFO, {
      title = "S2T",
      icon = "✓",
    })
  else
    vim.notify("[S2T]✓ " .. msg, vim.log.levels.INFO)
  end
end

function M.error(msg)
  if notify_available then
    notify(msg, vim.log.levels.ERROR, {
      title = "S2T",
      timeout = 5000,
    })
  else
    vim.notify("[S2T]✗ " .. msg, vim.log.levels.ERROR)
  end
end
```

### 5.5 "录音 → 转写 → 输出"流程（时序）

```
User                Neovim (Lua)         sox         Doubao (ASR)        History Store
  |                       |                |                |                    |
  |---- :S2TRecord ------>|                |                |                    |
  |                       |                |                |                    |
  |                 [show_recording_status]                 |                    |
  |                       |                |                |                    |
  |                       |-- spawn sox -->|                |                    |
  |                       |                |                |                    |
  |                       |<----- recording stream ---------|                    |
  |                       |                |                |                    |
  |                 [update timer: 0.1s, 0.2s...]           |                    |
  |                       |                |                |                    |
  |---- :S2TRecord ------>|                |                |                    |
  |      (stop)           |                |                |                    |
  |                       |-- stop() ----->|                |                    |
  |                       |                |                |                    |
  |                 [close recording UI]   |                |                    |
  |                 [show_transcription_progress]           |                    |
  |                       |                |                |                    |
  |                       |------------ connect WSS ------->|                    |
  |                       |                                 |                    |
  |                       |<------- partial result ---------|                    |
  |                 [update_partial("正在识别...")]          |                    |
  |                       |                                 |                    |
  |                       |<------- final result -----------|                    |
  |                 [update_final("完整文本")]               |                    |
  |                       |                                 |                    |
  |                       |--------------------------------- save ------------->|
  |                       |                                                      |
  |<-- insert/copy -------|                                                      |
  |                       |                                                      |
```

### 5.6 "转写结果 → DeepSeek 处理"流程（时序）

```
User       fzf-lua       Neovim (Lua)    Terms/Sanitize    DeepSeek      History Store
  |            |               |                |              |                |
  |-- :S2THistory ------------>|                |              |                |
  |            |               |                |              |                |
  |            |<-- show_history()               |              |                |
  |            |               |                |              |                |
  |-- select + Ctrl-p -------->|                |              |                |
  |            |               |                |              |                |
  |            |<-- select_polish_task()         |              |                |
  |            |               |                |              |                |
  |-- select task ------------>|                |              |                |
  |    (polish)                |                |              |                |
  |            |               |                |              |                |
  |            |<-- select_prompt()              |              |                |
  |            |               |                |              |                |
  |-- select prompt ---------->|                |              |                |
  |    (default)               |                |              |                |
  |                            |                |              |                |
  |                            |-- preprocess ->|              |                |
  |                            |   (terms.correct())           |                |
  |                            |                |              |                |
  |                            |<-- corrected text ------------|                |
  |                            |                               |                |
  |                            |-------- POST /chat/completions ------------->  |
  |                            |                               |                |
  |                            |<--------- polished text ------|                |
  |                            |                               |                |
  |                            |-- postprocess ->              |                |
  |                            |   (sanitize.clean())          |                |
  |                            |                               |                |
  |                            |<-- final text ----------------|                |
  |                            |                                                |
  |<-- show_comparison() ------|                                                |
  |    (original vs polished)  |                                                |
  |                            |                                                |
  |-- press <CR> ------------->|                                                |
  |    (accept)                |                                                |
  |                            |---------------------------------------- update ->|
  |                            |                                                |
  |<-- insert text ------------|                                                |
  |                            |                                                |
```

---

## 6. 大模型交互实现细节（Lua 版对齐现有策略）

### 6.1 Doubao（ASR）实现拆解

对齐 `src/utils/ai/doubao-client.ts` 的关键点：

- **连接**：`wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async`
- **Header 认证**：`X-Api-App-Key`、`X-Api-Access-Key`、`X-Api-Resource-Id`、`X-Api-Request-Id`
- **协议帧**：`header(4) + seq(int32) + payload_len(uint32) + payload`
- **payload**：config 为 JSON（可 gzip），audio 为 raw PCM（可 gzip）
- **支持事件**：`event=150`（握手成功），`event=153`（失败），以及 `is_last_package` 终止标志

#### 建议实现路径（规划）：

**MVP 优先可用：bridge 适配层**（复用本仓库 TS 客户端逻辑编译为 CLI），Lua 负责：
- 录音与文件管理
- 调用 bridge（输入 wav/pcm 路径，输出 JSON result）
- partial/final 事件通过 stdout 行协议回传（可选）

**纯 Lua（native）版本**：在验证可行依赖后实现：
- **WSS/TLS**：需要可用的 TLS/WebSocket 库（或 vendor/luarocks）
- **GZIP**：需要 zlib/gzip（或调整协议为 `NO_COMPRESSION`，若服务端允许）
- **事件与超时**：对齐 `transcription.ts` 的动态超时策略

该拆分保证：即使 native 依赖受限，插件仍能用；同时为"最终 Lua 化"留出清晰替换点。

### 6.2 DeepSeek（文本处理）实现拆解

对齐 `src/utils/ai/deepseek-client.ts` 的关键点：

- **endpoint**：`POST {baseUrl}/chat/completions`（OpenAI 兼容）
- **messages**：`system + user`（user 内含 `请对以下文本进行{task}`）
- **特殊任务处理**：
  - 润色/纠错：检测编程内容 → 术语纠错预处理
  - vibe coding：更强清理 + 输出长度强约束（超出则 stricter retry）
  - 非扩写任务：输出过长时重试一次更严格指令

#### Lua 实现建议：

- **HTTP**：优先 `curl`（内置依赖最少）；可选支持 `plenary.curl`（若用户已安装 plenary）。
- **JSON**：用 `vim.json.decode/encode`（Neovim 内置）。
- **长度预算**：沿用"按字符估 token"近似策略（与 TS 同思路即可）。
- **重试策略**：封装为 `deepseek.request_with_retry(task, text, opts)`，并将"严格提示词"作为二次请求分支。

```lua
-- lua/s2t/ai/deepseek.lua
local M = {}

function M.request_with_retry(task, text, opts)
  opts = opts or {}
  local max_retries = opts.max_retries or 1
  
  -- 预处理
  if task == 'polish' or task == 'correct' then
    text = require('s2t.text.terms').correct(text)
  end
  
  local messages = {
    { role = 'system', content = M.get_system_prompt(task) },
    { role = 'user', content = M.get_user_prompt(task, text) },
  }
  
  for attempt = 1, max_retries + 1 do
    local result = M._request(messages, opts)
    
    if result.success then
      local output = result.text
      
      -- 后处理
      if task == 'vibe_coding' then
        output = require('s2t.text.sanitize').clean_vibe_coding(output)
      end
      
      -- 长度检查
      if M._should_retry_length(task, text, output) and attempt <= max_retries then
        messages[2].content = M.get_stricter_prompt(task, text)
      else
        return { success = true, text = output }
      end
    else
      if attempt <= max_retries then
        vim.wait(1000 * attempt) -- exponential backoff
      else
        return { success = false, error = result.error }
      end
    end
  end
end

function M._request(messages, opts)
  local baseUrl = opts.baseUrl or os.getenv('DEEPSEEK_BASE_URL') or 'https://api.deepseek.com'
  local apiKey = opts.apiKey or os.getenv('DEEPSEEK_API_KEY')
  
  local body = vim.json.encode({
    model = opts.model or 'deepseek-chat',
    messages = messages,
    temperature = opts.temperature or 0.3,
  })
  
  local cmd = string.format(
    "curl -s -X POST '%s/chat/completions' -H 'Authorization: Bearer %s' -H 'Content-Type: application/json' -d '%s'",
    baseUrl, apiKey, body:gsub("'", "'\\''")
  )
  
  local result = vim.fn.system(cmd)
  local ok, data = pcall(vim.json.decode, result)
  
  if ok and data.choices and data.choices[1] then
    return {
      success = true,
      text = data.choices[1].message.content
    }
  else
    return {
      success = false,
      error = data.error or "Unknown error"
    }
  end
end
```

---

## 7. 配置/存储/日志（Neovim 版落地方式）

### 7.1 配置与凭证

#### `setup({ ... })`：普通配置
```lua
require('s2t').setup({
  -- 录音配置
  audio = {
    sample_rate = 16000,
    channels = 1,
    format = 'wav',
    save_recordings = true,  -- 是否保留音频文件
  },
  
  -- ASR 配置
  doubao = {
    adapter = 'bridge',  -- 'bridge' or 'native'
    bridge_path = nil,   -- 自动查找或指定路径
    language = 'zh-CN',
    enable_partial = true,
  },
  
  -- 文本处理配置
  deepseek = {
    model = 'deepseek-chat',
    temperature = 0.3,
    default_task = 'polish',
  },
  
  -- 输出配置
  output = {
    default_action = 'insert',  -- 'insert', 'clipboard', 'register'
    show_comparison = true,      -- 润色后是否显示对比
  },
  
  -- 历史配置
  history = {
    max_items = 1000,
    auto_cleanup_days = 30,
  },
  
  -- UI 配置
  ui = {
    use_notify = true,  -- 是否使用 nvim-notify
    fzf_lua_opts = {},  -- 传递给 fzf-lua 的额外配置
  },
})
```

#### 凭证建议优先级：
1. **环境变量**（默认推荐，避免落盘）：
   - `DOUBAO_APP_KEY`
   - `DOUBAO_ACCESS_TOKEN`
   - `DOUBAO_RESOURCE_ID`
   - `DEEPSEEK_API_KEY`
   
2. **用户 config**（`init.lua` 中写入，仍不建议提交）
3. **可选**：本地加密存储（macOS Keychain / pass / gpg），作为增强项

### 7.2 数据文件（建议位置）

```
stdpath("data")/s2t/
├── history.json                 历史记录（结构对齐 Raycast 的 TranscriptionHistoryItem）
├── custom-prompts.json          自定义提示词
├── programming-dictionary.json  自定义术语词典
├── logs/
│   └── s2t.log          运行日志（或对齐 /tmp flag 方案）
└── audio/                       可选保留的录音文件
    ├── 20240115_143022.wav
    └── 20240115_143156.wav
```

#### 历史记录结构示例：
```json
{
  "version": "1.0",
  "items": [
    {
      "id": "uuid-xxxx",
      "timestamp": "2024-01-15T14:30:22Z",
      "text": "原始转写文本",
      "polished_text": "润色后文本（可选）",
      "language": "zh-CN",
      "provider": "Doubao",
      "model": "streaming_v3",
      "duration": 15.3,
      "audio_path": "/path/to/audio/20240115_143022.wav",
      "task_type": "polish",
      "prompt_used": "default_polish"
    }
  ],
  "stats": {
    "total_count": 156,
    "total_duration": 2345.6
  }
}
```

### 7.3 调试开关

对齐当前仓库习惯：

- **debug flag 文件**：`/tmp/speech-to-text-debug.flag`
- Neovim 版也可提供：
  - `:S2TDebugOn` / `:S2TDebugOff`（创建/删除 flag）
  - 并让日志落盘更详细

```lua
-- lua/s2t/util/log.lua
local M = {}

local log_file = vim.fn.stdpath('data') .. '/s2t/logs/s2t.log'
local debug_flag = '/tmp/speech-to-text-debug.flag'

function M.is_debug_enabled()
  return vim.fn.filereadable(debug_flag) == 1
end

function M.debug(msg, data)
  if not M.is_debug_enabled() then return end
  
  local entry = {
    level = 'DEBUG',
    timestamp = os.date('%Y-%m-%d %H:%M:%S'),
    message = msg,
    data = data,
  }
  
  local line = vim.json.encode(entry) .. '\n'
  local f = io.open(log_file, 'a')
  if f then
    f:write(line)
    f:close()
  end
end

function M.info(msg, data)
  -- 类似实现
end

function M.error(msg, data)
  -- 总是记录 error，不受 debug flag 限制
end
```

---

## 8. 开发里程碑（建议拆分）

```mermaid
gantt
    title S2T.nvim - Milestones
    dateFormat  MM-DD
    
    section Phase 0 (Scaffold)
    Plugin skeleton + commands           :p0-1, 12-15, 2d
    UI dependencies check                :p0-2, after p0-1, 1d
    fzf-lua integration shell            :p0-3, after p0-2, 1d
    nui.nvim integration shell           :p0-4, after p0-2, 1d
    
    section Phase 1 (Recording + ASR)
    sox recorder + file mgmt             :p1-1, 12-19, 2d
    nui.nvim recording status UI         :p1-2, after p1-1, 1d
    doubao bridge adapter (MVP)          :p1-3, after p1-1, 3d
    nui.nvim transcription progress UI   :p1-4, after p1-3, 1d
    output to buffer/clipboard           :p1-5, after p1-4, 1d
    
    section Phase 2 (Polish)
    deepseek client (curl)               :p2-1, 12-25, 2d
    tasks/prompts + retry strategy       :p2-2, after p2-1, 2d
    nui.nvim comparison window           :p2-3, after p2-2, 1d
    fzf-lua task/prompt selection        :p2-4, after p2-2, 1d
    
    section Phase 3 (History + Dict)
    history store + fzf-lua actions      :p3-1, 12-30, 2d
    custom prompts manager (fzf-lua)     :p3-2, after p3-1, 2d
    terms dictionary manager (fzf-lua)   :p3-3, after p3-2, 2d
    nvim-notify integration              :p3-4, after p3-1, 1d
    
    section Phase 4 (Native ASR, optional)
    doubao native ws/tls/gzip research   :p4-1, 01-07, 3d
    partial realtime UI polish           :p4-2, after p4-1, 2d
    performance optimization             :p4-3, after p4-2, 2d
```

### 里程碑详细说明：

#### Phase 0: 脚手架（12/15-12/18，4天）
- [x] 插件目录结构
- [x] 命令注册系统
- [x] 依赖检查（fzf-lua, nui.nvim, nvim-notify）
- [x] fzf-lua 基础集成
- [x] nui.nvim 基础集成

#### Phase 1: 录音 + ASR（12/19-12/24，6天）
- [ ] Sox 录音器实现
- [ ] 录音状态浮窗（nui.nvim）
- [ ] Doubao bridge 适配器
- [ ] 转写进度显示（nui.nvim，partial + final）
- [ ] 输出到 buffer/剪贴板

#### Phase 2: 润色（12/25-12/29，5天）
- [ ] DeepSeek 客户端（curl）
- [ ] 任务类型 + 提示词系统
- [ ] 重试策略（长度约束）
- [ ] 对比窗口（nui.nvim）
- [ ] 任务/提示词选择器（fzf-lua）

#### Phase 3: 历史 + 词典（12/30-01/05，7天）
- [ ] 历史存储系统
- [ ] 历史列表 UI（fzf-lua）
- [ ] 自定义提示词管理（fzf-lua）
- [ ] 术语词典管理（fzf-lua）
- [ ] nvim-notify 集成

#### Phase 4: Native ASR（可选）（01/07-01/13，7天）
- [ ] WebSocket/TLS/GZIP 依赖研究
- [ ] Doubao native 实现
- [ ] Partial results 实时优化
- [ ] 性能优化与测试

---

## 9. 风险与备选方案

### 9.1 主要风险：WSS + GZIP + 二进制协议在 Neovim Lua 环境实现难度高

**问题**：
- TLS/WebSocket/gzip 在"纯 Lua + Neovim 内置"环境可能缺库，需要外部依赖
- 二进制协议解析在 Lua 中较复杂

**备选方案**：
1. **MVP：bridge 适配器优先**
   - 复用本仓库 TS 实现，编译为独立 CLI
   - Lua 通过 `vim.system()` 调用，stdin/stdout 传输
   - 保证功能可用性

2. **后续：逐步 native 化**
   - 探索 LuaRocks 依赖：`lua-websockets`, `lua-zlib`
   - 或使用 Neovim 的 `vim.loop` + 外部 WebSocket 库
   - 作为增强项，非必需

### 9.2 录音依赖与权限

**问题**：
- macOS 下 SoX 需要麦克风权限；首次失败要给出"系统设置→隐私→麦克风"提示
- Windows/Linux 录音工具差异

**备选方案**：
1. **允许用户自定义录音命令**
   ```lua
   setup({
     audio = {
       record_command = 'arecord -f S16_LE -r 16000 -c 1 -t wav %output%',
       -- 或 ffmpeg, rec 等
     }
   })
   ```

2. **提供多平台检测与建议**
   - 检测操作系统
   - 推荐对应录音工具
   - 首次失败时给出安装/权限指引

### 9.3 UI 库依赖问题

**问题**：
- 用户可能未安装 fzf-lua 或 nui.nvim

**备选方案**：
1. **启动时检查依赖**
   ```lua
   function M.check_dependencies()
     local missing = {}
     
     if not pcall(require, 'fzf-lua') then
       table.insert(missing, 'fzf-lua')
     end
     
     if not pcall(require, 'nui.popup') then
       table.insert(missing, 'nui.nvim')
     end
     
     if #missing > 0 then
       vim.notify(
         string.format(
           "S2T requires: %s\nPlease install them via your plugin manager.",
           table.concat(missing, ', ')
         ),
         vim.log.levels.ERROR
       )
       return false
     end
     
     return true
   end
   ```

2. **降级方案（可选）**
   - fzf-lua 缺失时使用 `vim.ui.select()`
   - nui.nvim 缺失时使用 `vim.api.nvim_open_win()` 原生浮窗
   - 功能可用，但体验较差

---

## 10. 验收标准（Definition of Done）

### 10.1 功能完整性

- [ ] `:S2TRecord` 能稳定录音并得到可用转写文本（>= 10 次连续操作无崩溃）
- [ ] `:S2THistory` 能搜索/预览/插入/复制/删除，fzf-lua actions 全部可用
- [ ] `:S2TPolish` 支持至少 4 种任务：润色、纠错、翻译、vibe coding（含长度约束与重试）
- [ ] `:S2TConfig` 配置向导能正确输入/验证/保存凭证
- [ ] 历史/提示词/词典持久化可用，数据不丢失

### 10.2 UI 体验

- [ ] nui.nvim 录音状态浮窗实时更新时长
- [ ] nui.nvim 转写进度显示 partial results（如果启用）
- [ ] nui.nvim 对比窗口清晰展示原文 vs 润色结果
- [ ] fzf-lua 历史列表支持模糊搜索、预览、多种 actions
- [ ] nvim-notify 通知不打断工作流（如已安装）

### 10.3 错误处理与日志

- [ ] 录音失败时给出明确提示（权限/依赖/路径问题）
- [ ] API 认证失败时给出配置指引
- [ ] 超时/网络错误有友好提示
- [ ] Debug 模式能定位常见错误（日志详细且结构化）

### 10.4 文档与示例

- [ ] README 包含安装、配置、使用示例
- [ ] 提供 lazy.nvim/packer/vim-plug 配置示例
- [ ] 包含常见问题排查指南
- [ ] API 文档（供高级用户扩展）

### 10.5 性能与稳定性

- [ ] 录音 + 转写耗时 < 1.5 倍实际音频时长（正常网络）
- [ ] 内存占用合理（< 50MB 常驻）
- [ ] 无明显的界面卡顿或阻塞
- [ ] 支持取消正在进行的录音/转写任务

---

## 附录

### A. 技术栈总结

| 组件 | 技术选型 | 用途 |
|------|---------|------|
| UI - 列表选择 | fzf-lua | 历史/任务/提示词/词典管理 |
| UI - 浮窗交互 | nui.nvim | 录音状态/进度/对比/输入 |
| UI - 通知 | nvim-notify（可选） | 轻量提示 |
| 录音 | Sox | 16kHz/16bit/mono WAV |
| ASR | Doubao WebSocket | bridge 优先，native 可选 |
| 文本处理 | DeepSeek REST | curl + 重试策略 |
| 存储 | JSON | vim.json + 原子写入 |
| 日志 | 结构化日志 | /tmp flag 控制 |

### B. 与 Raycast 版本的主要差异

| 方面 | Raycast 版 | Neovim 版 |
|------|-----------|----------|
| UI 框架 | React | fzf-lua + nui.nvim |
| 录音触发 | 全局快捷键 | Neovim 命令 |
| 结果展示 | HUD/列表视图 | buffer/浮窗/寄存器 |
| 历史管理 | Raycast 列表 | fzf-lua 模糊搜索 |
| 提示词编辑 | Form UI | fzf-lua + nui.nvim 输入框 |
| 配置存储 | Raycast prefs + 本地 | 环境变量 + stdpath(data) |
| 平台 | macOS only | macOS/Linux/Windows |

### C. 后续增强方向

1. **多语言支持**：界面/提示词本地化
2. **云同步**：历史/配置跨设备同步（可选 Git/Dropbox）
3. **插件生态**：提供 API 供其他插件集成
4. **语音唤醒**：探索免手工触发的录音方式
5. **更多 ASR 服务**：支持 OpenAI Whisper、Google Cloud Speech 等
6. **流式转写**：边录边转，降低延迟

---

**文档版本**：v1.0  
**最后更新**：2024-01-15  
**作者**：pittcat
