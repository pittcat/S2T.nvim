# S2T.nvim 架构文档

[English](ARCHITECTURE.md) | [中文](ARCHITECTURE.zh.md)

> 本文档详细描述 S2T.nvim 插件的架构设计、核心模块实现、数据流和设计决策。

## 目录

- [1. 项目概述](#1-项目概述)
- [2. 整体架构](#2-整体架构)
- [3. 目录结构](#3-目录结构)
- [4. 核心模块详解](#4-核心模块详解)
- [5. 数据流图](#5-数据流图)
- [6. UI 组件架构](#6-ui-组件架构)
- [7. 文件存储结构](#7-文件存储结构)
- [8. 关键设计决策](#8-关键设计决策)
- [9. 错误处理策略](#9-错误处理策略)
- [10. 扩展指南](#10-扩展指南)
- [11. 性能优化](#11-性能优化)

---

## 1. 项目概述

### 1.1 简介

S2T.nvim 是一个 Neovim 语音转文字插件，实现了以下核心功能：

- **一键录音**：使用 SoX 录制 16kHz/16bit/mono 格式的 WAV 音频
- **语音转写**：通过豆包 SeedASR REST API 将音频转为文字
- **文本润色**：可选使用 DeepSeek 对转写文本进行润色、改写、翻译等处理
- **历史管理**：保存转写历史，支持搜索、重新转写、删除等操作
- **术语纠错**：内置编程术语修正规则（`text/terms.lua`）

### 1.2 技术栈

| 层级 | 技术 | 用途 |
|------|------|------|
| UI 层 | Neovim API + nui.nvim | 浮窗、弹窗、输入框 |
| UI 层 | fzf-lua | 历史/日志/目标的可搜索列表 |
| 核心层 | Lua 5.1+ | 流程编排、状态管理、命令注册 |
| 桥接层 | Python 3 + urllib | HTTP REST 客户端、音频处理 |
| 音频层 | SoX | 音频录制 |
| 外部服务 | 豆包 SeedASR | 语音识别 |
| 外部服务 | DeepSeek | 文本处理 |

### 1.3 核心设计理念

1. **异步非阻塞**：所有耗时操作（录音、转写、API 调用）都是异步执行的，不会阻塞 Neovim
2. **多标签页支持**：每个标签页维护独立的会话状态，互不干扰
3. **上下文追踪**：使用 extmark 记录用户光标位置，确保异步操作完成后回到正确位置
4. **优雅降级**：优先使用高级 UI 组件，不存在时回退到简单方案

---

## 2. 整体架构

### 2.1 架构分层图

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                              UI Layer                                       │
├─────────────────────────────────────────────────────────────────────────────┤
│  ┌──────────────┐  ┌──────────────┐  ┌──────────────┐  ┌────────────────┐  │
│  │    Commands  │  │   fzf-lua    │  │   nui.nvim   │  │   vim.notify   │  │
│  │  (:S2T*)     │  │  Lists       │  │  Popups      │  │  Notifications │  │
│  └──────┬───────┘  └──────┬───────┘  └──────┬───────┘  └───────┬────────┘  │
└─────────┼──────────────────┼──────────────────┼──────────────────┼──────────┘
          │                  │                  │                  │
          └──────────────────┴──────────────────┴──────────────────┘
                                   │
┌──────────────────────────────────┴──────────────────────────────────────────┐
│                             Core Layer                                       │
├─────────────────────────────────────────────────────────────────────────────┤
│  ┌─────────────────────────────────────────────────────────────────────┐    │
│  │                    orchestrator.lua                                  │    │
│  │    ┌─────────────────────────────────────────────────────────────┐  │    │
│  │    │  核心职责：流程编排、状态管理、任务协调、取消处理            │  │    │
│  │    │                                                             │  │    │
│  │    │  主要功能：                                                 │  │    │
│  │    │  • toggle_record()      - 开始/停止录音并转写               │  │    │
│  │    │  • transcribe_wav()     - 转写 WAV 文件                    │  │    │
│  │    │  • polish_interactive() - 交互式文本润色                   │  │    │
│  │    │  • cancel()             - 取消正在进行的任务                │  │    │
│  │    │  • Per-Tabpage Session  - 多标签页独立状态管理              │  │    │
│  │    │  • Origin Tracking      - 操作上下文追踪                    │  │    │
│  │    └─────────────────────────────────────────────────────────────┘  │    │
│  └─────────────────────────────────────────────────────────────────────┘    │
│  ┌──────────────┐  ┌──────────────┐  ┌──────────────┐  ┌────────────────┐  │
│  │  commands    │  │   health     │  │     jobs     │  │    config      │  │
│  │  .lua        │  │   .lua       │  │   async proc │  │    .lua        │  │
│  └──────────────┘  └──────────────┘  └──────────────┘  └────────────────┘  │
└─────────────────────────────────────────────────────────────────────────────┘
                                   │
┌──────────────────────────────────┴──────────────────────────────────────────┐
│                          Business Logic Layer                                │
├─────────────────────────────────────────────────────────────────────────────┤
│  ┌──────────────┐  ┌──────────────┐  ┌──────────────┐  ┌────────────────┐  │
│  │   recorder   │  │   doubao     │  │   deepseek   │  │    history     │  │
│  │    SoX       │  │    ASR       │  │    AI        │  │    Store       │  │
│  │   .lua       │  │   .lua       │  │   .lua       │  │   .lua         │  │
│  │              │  │              │  │              │  │                │  │
│  │ • start()    │  │ • transcribe │  │ • polish()   │  │ • add()        │  │
│  │ • stop()     │  │   _wav()     │  │ • rewrite()  │  │ • list()       │  │
│  │              │  │              │  │ • translate()│  │ • delete()     │  │
│  │              │  │              │  │              │  │                │  │
│  │              │  │   bridge/    │  │              │  │                │  │
│  │              │  │doubao_bridge │  │              │  │                │  │
│  │              │  │    .py       │  │              │  │                │  │
│  └──────────────┘  └──────┬───────┘  └──────────────┘  └────────────────┘  │
└─────────────────────────────────────────────────────────────────────────────┘
                                   │
┌──────────────────────────────────┴──────────────────────────────────────────┐
│                          Storage Layer                                       │
├─────────────────────────────────────────────────────────────────────────────┤
│  ┌──────────────┐  ┌──────────────┐  ┌──────────────┐  ┌────────────────┐  │
│  │   config     │  │  credentials │  │   history    │  │     audio      │  │
│  │   .json      │  │   .json      │  │   .json      │  │   *.wav        │  │
│  │              │  │              │  │              │  │                │  │
│  │ • 用户配置   │  │ • API 密钥   │  │ • 转写记录   │  │ • 录音文件    │  │
│  │ • 0600 权限  │  │ • 0600 权限  │  │ • 持久化     │  │ • 可选保存    │  │
│  └──────────────┘  └──────────────┘  └──────────────┘  └────────────────┘  │
└─────────────────────────────────────────────────────────────────────────────┘
```

### 2.2 ANSI C 风格架构图

```c
/*
 * ╔══════════════════════════════════════════════════════════════════════╗
 * ║                         S2T.NVIM ARCHITECTURE                        ║
 * ╠══════════════════════════════════════════════════════════════════════╣
 * ║                                                                      ║
 * ║   ┌──────────────────────────────────────────────────────────────┐   ║
 * ║   │                        UI LAYER                               │   ║
 * ║   │  ┌─────────┐  ┌─────────┐  ┌─────────┐  ┌─────────────────┐  │   ║
 * ║   │  │Commands │  │ fzf-lua │  │nui.nvim │  │   vim.notify    │  │   ║
 * ║   │  │(:S2T*)  │  │  Lists  │  │ Popups  │  │  Notifications  │  │   ║
 * ║   │  └────┬────┘  └────┬────┘  └────┬────┘  └───────┬─────────┘  │   ║
 * ║   └───────┼────────────┼────────────┼────────────────┼───────────┘   ║
 * ║           │            │            │                │                ║
 * ║   ┌───────┴────────────┴────────────┴────────────────┴───────────┐   ║
 * ║   │                       CORE LAYER                               │   ║
 * ║   │                                                               │   ║
 * ║   │  ┌─────────────────────────────────────────────────────────┐  │   ║
 * ║   │  │                   ORCHESTRATOR.LUA                      │  │   ║
 * ║   │  │                                                         │  │   ║
 * ║   │  │  struct orchestrator_state_t {                          │  │   ║
 * ║   │  │      session_t *sessions;     // per-tabpage sessions  │  │   ║
 * ║   │  │      origin_t *origin;        // cursor position       │  │   ║
 * ║   │  │      pending_confirms_t *pending; // cross-tab results │  │   ║
 * ║   │  │  };                                                      │  │   ║
 * ║   │  │                                                         │  │   ║
 * ║   │  │  methods:                                                │  │   ║
 * ║   │  │    toggle_record()    → record → transcribe flow        │  │   ║
 * ║   │  │    transcribe_wav()   → doubao → confirm popup          │  │   ║
 * ║   │  │    polish_interactive() → deepseek → compare popup      │  │   ║
 * ║   │  │    cancel()           → SIGTERM to all jobs             │  │   ║
 * ║   │  └─────────────────────────────────────────────────────────┘  │   ║
 * ║   │                                                               │   ║
 * ║   │  ┌─────────┐  ┌─────────┐  ┌─────────┐  ┌─────────────────┐  │   ║
 * ║   │  │commands │  │ health  │  │  jobs   │  │     config      │  │   ║
 * ║   │  │  .lua   │  │  .lua   │  │async I/O│  │     .lua        │  │   ║
 * ║   │  │         │  │         │  │         │  │                 │  │   ║
 * ║   │  │ Command │  │ Health  │  │ spawn() │  │ get() → setup() │  │   ║
 * ║   │  │ Register│  │ Check   │  │ cancel()│  │ deep_merge()    │  │   ║
 * ║   │  └─────────┘  └─────────┘  └─────────┘  └─────────────────┘  │   ║
 * ║   └───────────────────────────────────────────────────────────────┘   ║
 * ║                              │                                          ║
 * ║   ┌──────────────────────────┴──────────────────────────────────────┐   ║
 * ║   │                    BUSINESS LOGIC LAYER                          │   ║
 * ║   │                                                                   │   ║
 * ║   │  ┌─────────────┐  ┌─────────────────────────┐  ┌──────────────┐ │   ║
 * ║   │  │  recorder   │  │         doubao          │  │   deepseek   │ │   ║
 * ║   │  │    SoX      │  │          ASR            │  │      AI      │ │   ║
 * ║   │  │   .lua      │  │          .lua           │  │     .lua     │ │   ║
 * ║   │  │             │  │                         │  │              │ │   ║
 * ║   │  │ start()     │  │ transcribe_wav()        │  │ polish()     │ │   ║
 * ║   │  │ stop()      │  │   └─→ bridge/doubao_    │  │ rewrite()    │ │   ║
 * ║   │  │             │  │         bridge.py       │  │ translate()  │ │   ║
 * ║   │  │             │  │         └─→ HTTP REST   │  │              │ │   ║
 * ║   │  └─────────────┘  └─────────────────────────┘  └──────────────┘ │   ║
 * ║   │                                                                   │   ║
 * ║   │  ┌─────────────┐  ┌──────────────────────────────────────────┐  │   ║
 * ║   │  │   history   │  │                   TEXT                    │  │   ║
 * ║   │  │    Store    │  │  ┌─────────┐  ┌───────────────────────┐  │  │   ║
 * ║   │  │   .lua      │  │  │sanitize │  │         terms          │  │  │   ║
 * ║   │  │             │  │  │  .lua   │  │          .lua          │  │  │   ║
 * ║   │  │ add()       │  │  │ Clean   │  │  Programming term      │  │  │   ║
 * ║   │  │ list()      │  │  │ text    │  │  correction           │  │  │   ║
 * ║   │  │ delete()    │  │  └─────────┘  └───────────────────────┘  │  │   ║
 * ║   │  └─────────────┘  └──────────────────────────────────────────┘  │   ║
 * ║   │                                                                   │   ║
 * ║   └───────────────────────────────────────────────────────────────────┘   ║
 * ║                              │                                          ║
 * ║   ┌──────────────────────────┴──────────────────────────────────────┐   ║
 * ║   │                     STORAGE LAYER                                │   ║
 * ║   │                                                                   │   ║
 * ║   │  ┌─────────┐  ┌─────────┐  ┌─────────┐  ┌─────────────────────┐ │   ║
 * ║   │  │ config  │  │  creden- │  │ history │  │        audio        │ │   ║
 * ║   │  │ .json   │  │tials    │  │ .json   │  │    *.wav files      │ │   ║
 * ║   │  │         │  │ .json   │  │         │  │                     │ │   ║
 * ║   │  │ User    │  │ API     │  │ Records │  │ 录音文件目录        │ │   ║
 * ║   │  │ Config  │  │ Keys    │  │ Store   │  │ (可选保存)          │ │   ║
 * ║   │  └─────────┘  └─────────┘  └─────────┘  └─────────────────────┘ │   ║
 * ║   │                                                                   │   ║
 * ║   │  ┌─────────┐                                                    │   ║
 * ║   │  │  logs/  │                                                    │   ║
 * ║   │  │s2t.log │                                                    │   ║
 * ║   │  │         │                                                    │   ║
 * ║   │  │ 应用日志│                                                    │   ║
 * ║   │  └─────────┘                                                    │   ║
 * ║   │                                                                   │   ║
 * ║   └───────────────────────────────────────────────────────────────────┘   ║
 * ║                                                                      ║
 * ╚══════════════════════════════════════════════════════════════════════╝
 */
```

### 2.3 Mermaid 架构图

```mermaid
graph TB
    subgraph UI_Layer["UI Layer"]
        CMD["Commands (:S2T*)"]
        FZF["fzf-lua Lists"]
        NUI["nui.nvim Popups"]
        NOTIFY["vim.notify"]
    end

    subgraph Core_Layer["Core Layer"]
        ORCH["Orchestrator"]
        CMDS["commands.lua"]
        HEALTH["health.lua"]
        JOBS["jobs.lua"]
        CONFIG["config.lua"]
    end

    subgraph Business_Layer["Business Logic Layer"]
        REC["recorder.lua<br/>SoX"]
        DOUBAO["doubao.lua<br/>ASR"]
        DEEPSEEK["deepseek.lua<br/>AI"]
        HISTORY["history.lua<br/>Store"]
        TEXT["text/ terms.lua<br/>sanitize.lua"]
    end

    subgraph Bridge_Layer["Bridge Layer"]
        PY["doubao_bridge.py<br/>Python"]
        HTTP["HTTP REST Client"]
    end

    subgraph Storage_Layer["Storage Layer"]
        CONFIG_FILE["config.json"]
        CRED_FILE["credentials.json"]
        HISTORY_FILE["history.json"]
        AUDIO_DIR["audio/ *.wav"]
        LOGS["logs/s2t.log"]
    end

    CMD --> ORCH
    FZF --> ORCH
    NUI --> ORCH
    NOTIFY --> ORCH

    ORCH --> REC
    ORCH --> DOUBAO
    ORCH --> DEEPSEEK
    ORCH --> HISTORY
    ORCH --> TEXT

    CMDS --> ORCH
    HEALTH --> ORCH
    JOBS --> REC
    JOBS --> DOUBAO
    JOBS --> DEEPSEEK
    CONFIG --> ORCH
    CONFIG --> DOUBAO
    CONFIG --> DEEPSEEK

    REC --> PY
    DOUBAO --> PY
    PY --> HTTP

    ORCH --> CONFIG_FILE
    ORCH --> CRED_FILE
    HISTORY --> HISTORY_FILE
    REC --> AUDIO_DIR
    ORCH --> LOGS
```

---

## 3. 目录结构

```
S2T.nvim/
├── plugin/                          # 插件入口
│   └── s2t.lua                      # 插件加载时执行 bootstrap()
│
├── lua/s2t/
│   ├── init.lua                     # 引导函数 + 自动命令设置
│   ├── commands.lua                 # 命令注册 (:S2T*)
│   ├── config.lua                   # 配置加载和管理
│   ├── health.lua                   # :checkhealth s2t 实现
│   │
│   ├── core/                        # 核心业务编排
│   │   ├── orchestrator.lua         # ⭐ 主编排器，状态管理
│   │   └── jobs.lua                 # 异步作业管理封装
│   │
│   ├── audio/                       # 音频处理
│   │   └── recorder.lua             # SoX 录音封装
│   │
│   ├── ai/                          # AI 服务集成
│   │   ├── doubao.lua               # 豆包 ASR 适配器
│   │   ├── deepseek.lua             # DeepSeek 文本处理
│   │   └── provider.lua             # AI 提供者选择
│   │
│   ├── bridge/                      # 跨语言桥接
│   │   └── doubao_bridge.py         # ⭐ Python HTTP 桥接
│   │
│   ├── store/                       # 数据持久化
│   │   └── history.lua              # 转写历史管理
│   │
│   ├── text/                        # 文本处理
│   │   ├── sanitize.lua             # 文本清洗
│   │   └── terms.lua                # 术语修正
│   │
│   ├── ui/                          # 用户界面
│   │   ├── nui/                     # nui.nvim 浮窗组件
│   │   │   ├── recording.lua        # 录音状态浮窗
│   │   │   ├── progress.lua         # 转写进度浮窗
│   │   │   ├── confirm.lua          # 结果确认弹窗
│   │   │   ├── compare.lua          # 对比浮窗
│   │   │   └── status.lua           # 状态浮窗
│   │   ├── fzf/                     # fzf-lua 列表组件
│   │   │   ├── history.lua          # 历史列表
│   │   │   └── logs.lua             # 日志列表
│   │   ├── config.lua               # 配置编辑器
│   │   ├── notify.lua               # 通知封装
│   │   └── system_notify.lua        # 系统通知
│   │
│   └── util/                        # 工具函数
│       ├── buffer.lua               # 缓冲区操作
│       ├── fs.lua                   # 文件系统操作
│       ├── uuid.lua                 # UUID 生成
│       ├── log.lua                  # 应用日志
│       └── debug_log.lua            # 调试日志（开发用）
│
├── doc/                             # 文档
│   └── s2t.txt                      # Vim 帮助文档
│
├── docs/                            # 额外文档
│   └── credentials.md               # 凭证配置说明
│
├── README.md                        # 项目说明
├── CLAUDE.md                        # Claude Code 指南
└── credentials.example.json         # 凭证模板
```

---

## 4. 核心模块详解

### 4.1 Orchestrator（编排器）⭐⭐⭐

#### 4.1.1 模块概述

`orchestrator.lua` 是整个插件的核心大脑，负责协调录音、转写、润色的完整工作流。

**文件路径**: `lua/s2t/core/orchestrator.lua`

**核心职责**:
- 维护每个标签页的独立会话状态
- 追踪用户操作上下文（光标位置、窗口、标签页）
- 协调 recorder、doubao、deepseek 等模块的交互
- 管理异步任务的生命周期和取消
- 处理跨标签页的确认弹窗显示

#### 4.1.2 数据结构

```c
/*
 * ╔══════════════════════════════════════════════════════════════════════╗
 * ║                    SESSION STRUCTURE                                 ║
 * ╠══════════════════════════════════════════════════════════════════════╣
 * ║                                                                      ║
 * ║   struct session_t {                                                ║
 * ║       job_t         *recording;         // 录音作业                  ║
 * ║       timer_t       *recording_timer;   // 录音计时器                ║
 * ║       popup_t       *recording_ui;      // 录音 UI                   ║
 * ║       job_t         *transcribe_job;    // 转写作业                  ║
 * ║       popup_t       *transcribe_ui;     // 转写 UI                   ║
 * ║       bool          transcribe_cancelled; // 转写是否被取消          ║
 * ║       job_t         *deepseek_job;      // DeepSeek 作业             ║
 * ║       popup_t       *deepseek_ui;       // DeepSeek UI               ║
 * ║       bool          deepseek_cancelled;  // DeepSeek 是否被取消      ║
 * ║       origin_t      *record_origin;      // 录音时的上下文           ║
 * ║       origin_t      *transcribe_origin;  // 转写时的上下文           ║
 * ║       origin_t      *deepseek_origin;    // DeepSeek 时的上下文      ║
 * ║   };                                                               ║
 * ║                                                                      ║
 * ║   struct origin_t {                                                 ║
 * ║       winid_t      winid;         // 窗口 ID                        ║
 * ║       tabpage_t    tabpage;       // 标签页 ID                      ║
 * ║       bufnr_t      bufnr;         // 缓冲区 ID                      ║
 * ║       cursor_pos   cursor;        // 光标位置 [行, 列]              ║
 * ║       extmark_id   mark_id;       // 标记 ID（用于恢复位置）        ║
 * ║   };                                                               ║
 * ║                                                                      ║
 * ║   struct orchestrator_state_t {                                     ║
 * ║       session_t    *sessions[tabpage_id];  // per-tabpage 会话      ║
 * ║       char         *last_audio_path;       // 最近录音文件           ║
 * ║       char         *last_text;             // 最近转写文本           ║
 * ║       char         *last_history_id;       // 最近历史记录 ID        ║
 * ║       pending_confirms_t *pending_confirms; // 待确认结果（跨标签页）║
 * ║   };                                                               ║
 * ║                                                                      ║
 * ╚══════════════════════════════════════════════════════════════════════╝
 */
```

#### 4.1.3 核心函数详解

##### `toggle_record()` - 录音开关

```lua
function M.toggle_record()
    -- 状态机逻辑：
    -- 1. 如果没有录音 → 开始录音
    -- 2. 如果正在录音 → 停止并转写
    -- 3. 如果正在转写 → 忽略（防止并发）
    -- 4. 如果其他标签页正在录音 → 忽略（防止多录音冲突）

    -- 开始录音流程：
    -- 1. capture_origin() → 记录当前上下文
    -- 2. recorder.start() → 启动 SoX 进程
    -- 3. start_recording_ui() → 显示录音浮窗
    -- 4. 启动计时器 → 定时更新录音时长/大小

    -- 停止录音流程：
    -- 1. recorder.stop() → SIGTERM 终止 SoX
    -- 2. wait_for_file_stable() → 等待文件写入完成
    -- 3. transcribe_wav() → 调用豆包转写
end
```

##### `stop_record_and_transcribe()` - 停止录音并转写

```lua
function M.stop_record_and_transcribe()
    -- 1. 停止录音
    session.recording = nil
    recorder.stop(rec)
    stop_timer(session.recording_timer)

    -- 2. 等待文件稳定（防止 SoX 正在写入时读取）
    wait_for_file_stable(path, function()
        -- 3. 验证文件
        if stat.size == 0 then
            -- 麦克风权限问题或 SoX 失败
            notify.error("Recording failed...")
            return
        end

        -- 4. 调用转写
        M.transcribe_wav(path, { origin = session.record_origin })
    end)
end
```

##### `transcribe_wav()` - 转写 WAV 文件

```lua
function M.transcribe_wav(path, opts)
    -- opts.origin: 操作上下文

    -- 1. 启动转写 UI
    start_transcribe_ui(session, origin)

    -- 2. 调用 doubao 模块转写
    session.transcribe_job = doubao.transcribe_wav(path, {
        on_status = function(msg)      -- 状态更新
        on_partial = function(text)    -- 部分结果
        on_final = function(text, metadata)  -- 最终结果
            -- 1. 保存到历史
            history.add({
                text = text,
                provider = "doubao",
                task_type = "raw",
                duration = metadata.duration,
                audio_path = cfg.audio.save_audio_files and path or nil,
            })

            -- 2. 显示确认弹窗
            -- 如果 origin tabpage 是当前 tabpage → 直接显示
            -- 否则保存到 pending_confirms，切换标签页时再显示
            confirm.open({
                on_accept = function(final_text)
                    paste_to_origin(origin, final_text)
                end,
                on_polish = function(final_text)
                    _polish_vibe(final_text, ...)
                end,
            })
        end,
        on_error = function(err)
            notify.error(err)
        end,
    })
end
```

##### `polish_interactive()` - 交互式润色

```lua
function M.polish_interactive()
    -- 1. 确定源文本
    local range = buffer.get_visual_range()
    if range then
        -- 可视选择区域
        source_text = buffer.get_selection_text()
        target = { type = "range", ... }
    elseif state.last_text then
        -- 最近转写结果
        source_text = state.last_text
        target = { type = "cursor" }
    else
        -- 当前行
        source_text = buffer.get_current_line()
        target = { type = "line", ... }
    end

    -- 2. 调用润色流程
    _polish_vibe(source_text, target, { origin = capture_origin() })
end
```

##### `cancel()` - 取消任务

```lua
function M.cancel()
    -- 按优先级取消：
    -- 1. 录音 → cancel_recording()
    -- 2. 转写作业 → session.transcribe_job.cancel("sigterm")
    -- 3. DeepSeek 作业 → session.deepseek_job.cancel("sigterm")

    -- 清理状态
    session.transcribe_cancelled = true
    clear_origin(session.transcribe_origin)
end
```

#### 4.1.4 Per-Tabpage Session 设计

```mermaid
flowchart TB
    subgraph Tabpage_1["Tabpage 1"]
        S1_1[recording_ui]
        S1_2[recording_timer]
    end

    subgraph Tabpage_2["Tabpage 2"]
        S2_1[transcribe_ui]
    end

    subgraph Tabpage_3["Tabpage 3"]
        S3_1[deepseek_ui]
    end

    sessions = {
        tabpage_1: { recording: S1, recording_timer: S1_2, ... },
        tabpage_2: { transcribe_ui: S2_1, ... },
        tabpage_3: { deepseek_ui: S3_1, ... }
    }

    -- 每个标签页独立工作，互不干扰
```

#### 4.1.5 跨标签页确认机制

```lua
-- 当转写完成但 origin tabpage 不是当前 tabpage 时
if origin.tabpage ~= current_tabpage then
    -- 保存到 pending_confirms
    pending_confirms[origin.tabpage] = {
        text = text,
        origin = origin,
        metadata = metadata,
        source_history_id = state.last_history_id,
        timestamp = os.time(),
    }

    -- 发送通知提醒用户
    notify.info(string.format("转写完成 (Tab %d)，切换到该标签页查看", origin.tabpage))
end

-- 用户切换到对应标签页时（TabEnter autocmd）
vim.api.nvim_create_autocmd("TabEnter", {
    callback = function()
        local current_tabpage = vim.api.nvim_get_current_tabpage()
        orchestrator.show_confirm_for_tabpage(current_tabpage)
    end,
})
```

### 4.2 Jobs（异步作业管理）

#### 4.2.1 模块概述

`jobs.lua` 封装了 Neovim 的 libuv 进程管理功能，提供跨平台的异步 I/O 支持。

**文件路径**: `lua/s2t/core/jobs.lua`

#### 4.2.2 核心数据结构

```c
/*
 * ╔══════════════════════════════════════════════════════════════════════╗
 * ║                     JOBS MODULE STRUCTURE                           ║
 * ╠══════════════════════════════════════════════════════════════════════╣
 * ║                                                                      ║
 * ║   struct job_t {                                                    ║
 * ║       int      id;              // 作业 ID（自增）                   ║
 * ║       pid_t    pid;             // 进程 ID                          ║
 * ║       uv_process_t *handle;     // libuv 进程句柄                   ║
 * ║       uv_pipe_t  stdout;        // stdout 管道                      ║
 * ║       uv_pipe_t  stderr;        // stderr 管道                      ║
 * ║       job_buffer_t stdout_state;// stdout 缓冲状态                   ║
 * ║       job_buffer_t stderr_state;// stderr 缓冲状态                   ║
 * ║                                                                      ║
 * ║       // 方法                                                        ║
 * ║       void cancel(signal);     // 发送信号取消                       ║
 * ║   };                                                               ║
 * ║                                                                      ║
 * ║   struct job_buffer_t {                                                  ║
 * ║       char     *buffer;        // 行缓冲                              ║
 * ║   };                                                               ║
 * ║                                                                      ║
 * ╚══════════════════════════════════════════════════════════════════════╝
 */
```

#### 4.2.3 核心函数详解

##### `spawn()` - 启动进程

```lua
function M.spawn(cmd, args, opts)
    -- opts = {
    --     cwd = nil,              -- 工作目录
    --     env = nil,              -- 环境变量
    --     on_stdout_line = nil,   -- stdout 行回调
    --     on_stderr_line = nil,   -- stderr 行回调
    --     on_exit = nil,          -- 退出回调
    -- }

    -- 1. 创建管道
    local stdout_pipe = uv.new_pipe(false)
    local stderr_pipe = uv.new_pipe(false)

    -- 2. 启动进程
    local handle, pid = uv.spawn(cmd, {
        args = args,
        stdio = { nil, stdout_pipe, stderr_pipe },
    }, function(code, signal)
        -- 进程退出回调
        flush_tail(stdout_state, opts.on_stdout_line)
        flush_tail(stderr_state, opts.on_stderr_line)
        close_handle(stdout_pipe)
        close_handle(stderr_pipe)
        close_handle(handle)
        active[job_id] = nil

        if opts.on_exit then
            vim.schedule(function()
                opts.on_exit(code, signal)
            end)
        end
    end)

    -- 3. 开始读取 stdout
    stdout_pipe:read_start(function(err, chunk)
        if err then return end

        -- 按行分割处理
        for _, line in ipairs(split_lines(stdout_state, chunk)) do
            vim.schedule(function()
                opts.on_stdout_line(line)
            end)
        end
    end)

    -- 4. 返回 job 对象
    return {
        id = job_id,
        pid = pid,
        handle = handle,
        cancel = function(signal)
            handle:kill(signal or "sigterm")
        end,
    }
end
```

##### 行缓冲处理

```lua
local function split_lines(state, chunk)
    -- state.buffer 累积未完成的行
    -- chunk 可能不包含完整的行（"partial result"）
    state.buffer = (state.buffer or "") .. chunk

    local lines = {}
    while true do
        local nl = state.buffer:find("\n", 1, true)
        if not nl then break end  -- 没有完整行

        local line = state.buffer:sub(1, nl - 1)
        state.buffer = state.buffer:sub(nl + 1)  -- 移除已处理部分
        table.insert(lines, line)
    end
    return lines
end
```

### 4.3 Recorder（录音模块）

#### 4.3.1 模块概述

`recorder.lua` 封装了 SoX 录音功能，提供跨平台的音频录制支持。

**文件路径**: `lua/s2t/audio/recorder.lua`

#### 4.3.2 SoX 命令构建

```lua
-- macOS 使用 coreaudio 驱动
local function default_sox_args(cfg, output_path)
    return {
        "-q",                           -- 静默模式
        "-t", "coreaudio", "default",   -- 输入设备
        "-b", tostring(cfg.audio.bit_depth),    -- 位深度 (16)
        "-c", tostring(cfg.audio.channels),     -- 通道数 (1)
        "-r", tostring(cfg.audio.sample_rate),  -- 采样率 (16000)
        "-e", cfg.audio.encoding,      -- 编码 (signed-integer)
        "-t", "wav",                   -- 输出格式
        output_path,                   -- 输出文件
    }
end

-- Linux 使用默认驱动
local function default_sox_args(cfg, output_path)
    return {
        "-q",                           -- 静默模式
        "-d",                           -- 默认设备
        "-b", tostring(cfg.audio.bit_depth),
        "-c", tostring(cfg.audio.channels),
        "-r", tostring(cfg.audio.sample_rate),
        "-e", cfg.audio.encoding,
        "-t", "wav",
        output_path,
    }
end
```

#### 4.3.3 核心函数详解

##### `start()` - 开始录音

```lua
function M.start()
    local cfg = require("s2t.config").get()

    -- 1. 验证依赖
    if vim.fn.executable(cfg.audio.sox) ~= 1 then
        error(string.format("Missing recording dependency: %s", cfg.audio.sox))
    end

    -- 2. 生成音频文件路径
    local output_path = generate_audio_path(cfg)
    -- 格式: ~/.local/share/nvim/s2t/audio/recording-20240115T120000Z-uuid.wav

    -- 3. 构建命令
    local cmd, args = build_record_command(cfg, output_path)

    -- 4. 启动进程
    local job = jobs.spawn(cmd, args, {
        on_stderr_line = function(line)
            table.insert(rec.stderr_lines, line)
        end,
        on_exit = function(code, signal)
            rec.exit_code = code
            rec.exit_signal = signal
        end,
    })

    -- 5. 返回 recorder 对象
    return {
        job = job,
        path = output_path,
        started_at = uv.hrtime(),
        stderr_lines = {},
    }
end
```

##### `stop()` - 停止录音

```lua
function M.stop(recorder)
    if not recorder or not recorder.job then
        return
    end
    -- 发送 SIGTERM 终止 SoX
    recorder.job.cancel("sigterm")
end
```

### 4.4 Doubao Bridge（Python 桥接层）⭐⭐

#### 4.4.1 模块概述

`doubao_bridge.py` 是 Python 编写的桥接层，负责与豆包 SeedASR REST API 通信。

**文件路径**: `lua/s2t/bridge/doubao_bridge.py`

**设计原因**:
1. 字节跳动 API 使用复杂的 HTTP REST 协议
2. Lua 缺乏成熟的 HTTP/SSL 库
3. Python 有 urllib + ssl 标准库，零依赖

#### 4.4.2 核心流程

```python
# doubao_bridge.py 核心流程

def main():
    """
    1. 读取音频文件 → Base64 编码
    2. 提交转录请求 (POST /submit)
    3. 轮询结果 (POST /query)
    4. 提取文本并输出
    """
    # 1. 读取音频
    info = read_wav_info(args.wav)  # 获取采样率、通道数
    audio_base64 = read_file_as_base64(args.wav)

    # 2. 提交请求
    response = submit_transcription(
        url=args.url,
        api_key=args.api_key,
        audio_base64=audio_base64,
        audio_info=info,
    )

    # 检查提交状态
    if status_code != "20000000":
        emit_error(f"submit failed: {status_code}")
        return 1

    # 3. 轮询结果
    while time.time() < deadline:
        query_resp = query_transcription(...)

        if status_code == "20000000":
            # 成功，提取结果
            text, metadata = extract_transcription_result(query_resp)
            emit_final(text, metadata={"duration": info["duration"]})
            break

        elif status_code in ("20000001", "20000002"):
            # 处理中，等待
            time.sleep(1.0)
            continue

        else:
            # 失败
            emit_error(f"query failed: {status_code}")
            break

    # 4. 输出 JSON 格式结果
    emit({"type": "final", "text": text, "metadata": {...}})
```

#### 4.4.3 API 协议详解

```
豆包 SeedASR REST API:

1. 提交转录
   POST https://openspeech.bytedance.com/api/v3/auc/bigmodel/submit
   Headers:
     Content-Type: application/json
     x-api-key: <API Key>
     X-Api-Resource-Id: volc.seedasr.auc
     X-Api-Request-Id: <Request ID>
   Body:
   {
     "user": { "uid": "S2T.nvim" },
     "audio": {
       "data": "<Base64 Audio>",
       "format": "wav",
       "rate": 16000,
       "bits": 16,
       "channel": 1
     },
     "request": {
       "model_name": "bigmodel",
       "enable_itn": true,
       "enable_punc": true
     }
   }

2. 查询结果
   POST https://openspeech.bytedance.com/api/v3/auc/bigmodel/query
   Headers:
     Content-Type: application/json
     x-api-key: <API Key>
     X-Api-Resource-Id: volc.seedasr.auc
     X-Api-Request-Id: <Request ID>

3. 状态码
   20000000 - 成功
   20000001 - 处理中
   20000002 - 排队中
   其他 - 失败
```

#### 4.4.4 响应结果解析

```python
def extract_transcription_result(response):
    """
    豆包 API 返回多种 JSON 结构，此函数尝试全部解析
    """
    # 结构 1: {"result": {"text": "..."}}
    if isinstance(resp_json.get("result"), dict):
        text = resp_json["result"].get("text")
        if text:
            return text, {"structure": "result.text"}

    # 结构 2: {"result": [{"text": "..."}, ...]}
    if isinstance(resp_json.get("result"), list):
        texts = [item["text"] for item in resp_json["result"] if item.get("text")]
        if texts:
            return " ".join(texts), {"structure": "result[].text"}

    # 结构 3: {"utterances": [{"text": "..."}, ...]}
    if isinstance(resp_json.get("utterances"), list):
        texts = [item["text"] for item in resp_json["utterances"] if item.get("text")]
        if texts:
            return " ".join(texts), {"structure": "utterances[].text"}

    return None, {"error": "unable to extract text"}
```

### 4.5 Doubao 适配器（Lua）

#### 4.5.1 模块概述

`doubao.lua` 是 Lua 侧的适配器，封装了调用 Python 桥接层的逻辑。

**文件路径**: `lua/s2t/ai/doubao.lua`

#### 4.5.2 核心函数详解

##### `transcribe_wav()` - 转写 WAV 文件

```lua
function M.transcribe_wav(wav_path, opts)
    opts = opts or {}
    local cfg = require("s2t.config").get()

    -- 1. 确定使用的 API Key
    -- 优先使用新版 api_key，回退到旧版 app_key（向后兼容）
    local effective_api_key = cfg.doubao.api_key or cfg.doubao.app_key

    if not effective_api_key then
        error("Doubao credentials not configured...")
    end

    -- 2. 构建命令行参数
    local args = {
        script_path, "--url", cfg.doubao.url,
        "--resource-id", cfg.doubao.resource_id,
        "--api-key", effective_api_key,
        "--request-id", uuid.v4(),
        "--wav", wav_path,
    }

    -- 3. 启动 Python 进程
    local job = jobs.spawn(cfg.bridge.python, args, {
        on_stdout_line = function(line)
            local ok, obj = pcall(vim.json.decode, line)

            if obj.type == "status" then
                opts.on_status(obj.message)
            elseif obj.type == "partial" then
                opts.on_partial(obj.text)
            elseif obj.type == "final" then
                opts.on_final(obj.text, obj.metadata)
            elseif obj.type == "error" then
                opts.on_error(obj.message)
            end
        end,
        on_exit = function(code, signal)
            if code ~= 0 and not final_received then
                opts.on_error(string.format("Bridge exited with code=%d", code))
            end
        end,
    })

    return job
end
```

### 4.6 Configuration（配置管理）

#### 4.6.1 模块概述

`config.lua` 管理配置的加载、合并和验证。

**文件路径**: `lua/s2t/config.lua`

#### 4.6.2 配置加载优先级

```
1. defaults.lua (默认配置)
         ↓ deep_merge
2. config.json (用户配置)
         ↓ deep_merge
3. credentials.json (凭证)
         ↓ deep_merge
4. 环境变量 (S2T_* 前缀)
         ↓ normalize
5. setup() 传入的配置
```

#### 4.6.3 核心数据结构

```lua
local defaults = {
    version = 1,
    paths = {
        base_dir = stdpath("data") .. "/s2t",
        config_file = "...",
        credentials_file = "...",
        history_file = "...",
        audio_dir = "...",
        logs_dir = "...",
        log_file = "...",
    },
    audio = {
        sox = "sox",
        sample_rate = 16000,
        channels = 1,
        bit_depth = 16,
        encoding = "signed-integer",
        save_audio_files = true,
    },
    doubao = {
        url = "https://openspeech.bytedance.com/api/v3/auc/bigmodel/submit",
        resource_id = "volc.seedasr.auc",
        api_key = nil,
        language = "auto",
        enable_itn = true,
        enable_punctuation = true,
    },
    bridge = {
        python = "python3",
        script = "lua/s2t/bridge/doubao_bridge.py",
    },
    deepseek = {
        enabled = true,
        api_key = nil,
        base_url = "https://api.deepseek.com",
        model = "deepseek-v4-pro",
    },
    output = {
        insert = true,
        replace_selection = false,
        yank = false,
        yank_register = "+",
    },
}
```

### 4.7 History Store（历史管理）

#### 4.7.1 模块概述

`history.lua` 负责转写历史的持久化存储。

**文件路径**: `lua/s2t/store/history.lua`

#### 4.7.2 数据结构

```json
{
  "version": 1,
  "items": [
    {
      "id": "550e8400-e29b-41d4-a716-446655440000",
      "timestamp": 1705312800,
      "text": "今天天气真好，适合出去散步。",
      "provider": "doubao",
      "task_type": "raw",
      "language": "zh",
      "duration": 15.3,
      "audio_path": "/Users/xxx/.local/share/nvim/s2t/audio/recording-xxx.wav",
      "metadata": {
        "request_id": "...",
        "model_usage": "..."
      }
    }
  ]
}
```

#### 4.7.3 核心函数详解

```lua
function M.add(item)
    -- 1. 读取现有历史
    local items = read_all(cfg)

    -- 2. 创建新记录
    local new_item = vim.tbl_deep_extend("force", {}, item)
    new_item.id = new_item.id or uuid.v4()
    new_item.timestamp = new_item.timestamp or os.time()
    new_item.title = new_item.title or title_from_text(new_item.text)

    -- 3. 插入头部
    table.insert(items, 1, new_item)

    -- 4. 限制数量
    while #items > cfg.history.max_items do
        table.remove(items)
    end

    -- 5. 写入文件
    write_all(cfg, items)

    return new_item
end
```

### 4.8 UI 组件详解

#### 4.8.1 Recording UI（录音浮窗）

**文件路径**: `lua/s2t/ui/nui/recording.lua`

```lua
function M.open(opts)
    local popup = Popup({
        relative = "editor",
        position = "50%",
        size = { width = 52, height = 8 },
        border = {
            style = "rounded",
            text = { top = " 🎙️  Recording ", top_align = "center" },
        },
    })

    -- 绑定快捷键
    vim.keymap.set("n", "q", opts.on_stop, { buffer = popup.bufnr })
    vim.keymap.set({ "n", "i" }, "<Esc>", opts.on_cancel, { buffer = popup.bufnr })

    -- 更新函数
    local function update(elapsed, path)
        lines[3] = string.format("  Duration: %.1fs", elapsed)
        local size_kb = stat.size / 1024.0
        lines[4] = string.format("  Size: %.1f KB", size_kb)
        set_lines(popup.bufnr, lines)
    end

    return { update = update, close = function() popup:unmount() end }
end
```

#### 4.8.2 Confirm UI（确认弹窗）

**文件路径**: `lua/s2t/ui/nui/confirm.lua`

```
┌─────────────────────────────────────────────────────┐
│  Trans (Enter paste | y copy | p polish | q cancel) │
│  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━  │
│                                                     │
│   转写文本内容...                                   │
│   第二行文本...                                    │
│   第三行文本...                                    │
│                                                     │
└─────────────────────────────────────────────────────┘

快捷键：
- Enter → on_accept (贴入文本)
- y     → yank (复制到剪贴板)
- p     → on_polish (进入润色流程)
- q     → on_cancel (取消)
```

#### 4.8.3 Compare UI（对比浮窗）

**文件路径**: `lua/s2t/ui/nui/compare.lua`

```
┌───────────────────────────────┬───────────────────────────────┐
│  Original                     │  Result - DeepSeek            │
├───────────────────────────────┼───────────────────────────────┤
│                               │                               │
│  function hello() {           │  -- 使用 Lua 实现              │
│    console.log("Hello");      │  local function hello()       │
│  }                            │      print("Hello")           │
│                               │  end                          │
│                               │                               │
└───────────────────────────────┴───────────────────────────────┘

快捷键：
- Enter → on_accept (应用结果)
- y     → yank (复制结果)
- q     → on_cancel (取消)
```

---

## 5. 数据流图

### 5.1 录音→转写→确认完整流程

```mermaid
sequenceDiagram
    participant User as 用户
    participant Orch as Orchestrator
    participant Recorder as Recorder
    participant Doubao as Doubao
    participant Bridge as Bridge (Python)
    participant API as 豆包 API
    participant History as History Store
    participant UI as Confirm UI

    User->>Orch: :S2TRecord
    Orch->>Orch: toggle_record()
    Orch->>Orch: capture_origin()
    Orch->>Recorder: start()
    Recorder->>Orch: job 对象
    Orch->>Orch: 启动计时器
    Orch->>UI: recording UI (显示状态)

    User->>Orch: :S2TRecord (再次执行)
    Orch->>Orch: toggle_record()
    Orch->>Recorder: stop()
    Recorder-->>Orch: 录音完成
    Orch->>Orch: wait_for_file_stable()

    Orch->>Doubao: transcribe_wav(path)
    Doubao->>Bridge: spawn(python3, args)
    Bridge->>API: POST /submit (音频 Base64)
    API-->>Bridge: task_id
    Bridge->>API: POST /query (轮询)
    API-->>Bridge: 状态 20000001/20000002
    Bridge->>Bridge: sleep(1)
    Bridge->>API: POST /query
    API-->>Bridge: 20000000 + 结果
    Bridge->>Bridge: 提取文本

    Bridge-->>Doubao: {"type": "final", "text": "..."}
    Doubao-->>Orch: on_final(text, metadata)
    Orch->>History: add({text, metadata})
    History-->>Orch: item

    alt origin tabpage == current tabpage
        Orch->>UI: confirm.open()
        UI-->>User: 显示结果
        User->>UI: Enter (确认)
        UI-->>Orch: on_accept()
        Orch->>Orch: paste_to_origin(text)
    else origin tabpage != current tabpage
        Orch->>Orch: 保存到 pending_confirms
        Orch->>User: notify("转写完成，切换到 Tab X")
    end
```

### 5.2 润色流程

```mermaid
flowchart TB
    START[:S2TPolish] --> SOURCE{确定源文本}
    SOURCE --> |visual selection| RANGE[获取选择区域]
    SOURCE --> |last result| LAST[使用最近转写]
    SOURCE --> |default| LINE[获取当前行]

    RANGE --> POLISH[_polish_vibe]
    LAST --> POLISH
    LINE --> POLISH

    POLISH --> PROVIDER[ai.provider.select]
    PROVIDER --> DEEPSEEK[deepseek.lua]

    DEEPSEEK --> COMPARE[compare.open]
    COMPARE --> USER{用户操作}
    USER --> |Enter| APPLY[apply_target]
    USER --> |y| YANK[yank_to_register]
    USER --> |q| CANCEL[clear_origin]
```

---

## 6. 文件存储结构

```
~/.local/share/nvim/s2t/
│
├── config.json              # 用户配置（不含密钥）
│   {
│     "version": 1,
│     "audio": { "save_audio_files": true },
│     "deepseek": { "model": "deepseek-v4-pro" },
│     "output": { "insert": true }
│   }
│
├── credentials.json         # API 密钥（0600 权限）
│   {
│     "doubao": { "apiKey": "..." },
│     "deepseek": { "apiKey": "..." }
│   }
│
├── history.json             # 转写历史
│   {
│     "version": 1,
│     "items": [
│       {
│         "id": "uuid",
│         "timestamp": 1705312800,
│         "text": "转写文本",
│         "provider": "doubao",
│         "task_type": "raw",
│         "duration": 15.3,
│         "audio_path": "/path/to/audio.wav",
│         "metadata": {...}
│       }
│     ]
│   }
│
├── prompts.json             # 自定义提示词
│
├── audio/                   # 录音文件目录
│   ├── recording-20240115T120000Z-uuid1.wav
│   ├── recording-20240115T123000Z-uuid2.wav
│   └── ...
│
└── logs/                    # 日志目录
    └── s2t.log              # 应用日志
```

---

## 7. 关键设计决策

### 7.1 为什么使用 Python Bridge？

| 方案 | 优点 | 缺点 |
|------|------|------|
| **Lua + luasocket** | 纯 Lua | 缺乏 SSL 支持，需要额外依赖 |
| **Lua + LuaRocks** | 功能完整 | 安装复杂，用户体验差 |
| **Python Bridge** | 零依赖、标准库完整、易调试 | 额外进程开销（可忽略） |
| **纯 HTTP 请求** | 无需进程 | Lua 无法处理复杂协议 |

**结论**：Python Bridge 是最佳平衡点。单个音频转写只需 1-2 秒，进程启动开销可忽略。

### 7.2 Per-Tabpage Session 设计

```c
/*
 * 多标签页会话隔离的好处：
 *
 * 1. 并发安全
 *    - 标签页 A 录音时，标签页 B 可以正常转写
 *    - 不会出现状态混淆
 *
 * 2. UI 正确性
 *    - 录音弹窗只会在启动录音的标签页显示
 *    - 转写完成时，如果用户在另一个标签页，保存到 pending_confirms
 *
 * 3. 状态独立
 *    - 每个标签页有独立的 recording、transcribe_job、deepseek_job
 *    - 切换标签页不影响各自的工作流
 */
```

### 7.3 Origin Tracking 机制

```lua
local function capture_origin()
    -- 在启动异步操作前，记录当前上下文
    local mark_id = vim.api.nvim_buf_set_extmark(
        bufnr, origin_ns,
        cursor[1] - 1, cursor[2],
        { right_gravity = true }
    )

    return {
        winid = vim.api.nvim_get_current_win(),
        tabpage = vim.api.nvim_get_current_tabpage(),
        bufnr = vim.api.nvim_get_current_buf(),
        cursor = vim.api.nvim_win_get_cursor(winid),
        mark_id = mark_id,  -- 用于恢复位置
    }
end

-- 异步操作完成后，恢复到原始位置并插入文本
local function goto_origin(origin)
    vim.api.nvim_win_gotoid(origin.winid)
    vim.api.nvim_set_current_buf(origin.bufnr)
    vim.api.nvim_win_set_cursor(0, origin.cursor)
end
```

### 7.4 配置优先级设计

```
环境变量 > 凭证文件 > 配置文件 > 默认值

这样设计的好处：
1. 环境变量适合临时测试
2. 凭证文件隔离敏感信息
3. 配置文件适合持久化设置
4. 默认值保证开箱即用
```

---

## 8. 错误处理策略

### 8.1 录音错误

```lua
-- 麦克风权限问题（macOS）
if vim.fn.has("mac") == 1 then
    notify.error(
        "Recording failed. Check microphone permission " ..
        "for Neovim/Terminal (System Settings → Privacy & Security → Microphone)."
    )
else
    notify.error("Recording failed. Check sox device/permission.")
end
```

### 8.2 转写错误

```lua
-- 凭证未配置
if not effective_api_key then
    error(string.format(
        "Doubao credentials not configured. Edit %s via :S2TConfig",
        cfg.paths.credentials_file
    ))
end

-- API 调用失败
on_error = function(err)
    notify.error(tostring(err))
end
```

### 8.3 用户取消处理

```lua
-- 设置取消标志，阻止错误显示
session.transcribe_cancelled = false

-- 转写回调中检查取消状态
on_error = function(err)
    if session.transcribe_cancelled then
        clear_origin(session.transcribe_origin)
        return  -- 不显示错误
    end
    notify.error(tostring(err))
end

-- 取消时设置标志
function M.cancel()
    if session.transcribe_job then
        session.transcribe_cancelled = true
        session.transcribe_job.cancel("sigterm")
    end
end
```

---

## 9. 扩展指南

### 9.1 添加新的 ASR 提供者

**步骤 1**: 创建新的适配器文件 `lua/s2t/ai/new_provider.lua`

```lua
local M = {}

function M.transcribe_wav(path, opts)
    opts = opts or {}
    local cfg = require("s2t.config").get()

    -- 构建命令或 HTTP 请求
    local job = jobs.spawn("python3", {
        "path/to/new_provider_bridge.py",
        "--audio", path,
        "--api-key", cfg.new_provider.api_key,
    }, {
        on_stdout_line = function(line)
            local ok, obj = pcall(vim.json.decode, line)
            if obj.type == "final" then
                opts.on_final(obj.text, obj.metadata)
            elseif obj.type == "error" then
                opts.on_error(obj.message)
            end
        end,
    })

    return job
end

return M
```

**步骤 2**: 在 orchestrator.lua 中集成

```lua
-- 添加到 provider 选择逻辑
local providers = {
    doubao = require("s2t.ai.doubao"),
    new_provider = require("s2t.ai.new_provider"),
}
```

### 9.2 添加新的 UI 组件

**示例**: 创建新的设置浮窗 `ui/nui/settings.lua`

```lua
local Popup = require("nui.popup")
local event = require("nui.utils.autocmd").event

function M.open(opts)
    opts = opts or {}

    local popup = Popup({
        relative = "editor",
        position = "50%",
        size = { width = 60, height = 20 },
        border = { style = "rounded", text = { top = " Settings ", top_align = "center" } },
    })

    popup:mount()

    -- 设置内容
    vim.api.nvim_buf_set_option(popup.bufnr, "buftype", "nofile")
    vim.api.nvim_buf_set_option(popup.bufnr, "modifiable", true)

    -- 绑定快捷键
    vim.keymap.set("n", "<Esc>", function()
        popup:unmount()
        if opts.on_close then opts.on_close() end
    end, { buffer = popup.bufnr })

    return {
        close = function() popup:unmount() end,
        update = function() end,
    }
end

return M
```

---

## 10. 性能优化

### 10.1 文件稳定性等待

```lua
local function wait_for_file_stable(path, cb)
    local tries = 0
    local last_size = -1
    local timer = uv.new_timer()

    -- 每 50ms 检查一次，最多 50 次（2.5秒超时）
    timer:start(0, 50, function()
        tries = tries + 1
        local stat = uv.fs_stat(path)
        local size = stat and stat.size or -1

        -- 文件大小稳定且非空
        if size > 0 and size == last_size then
            timer:close()
            vim.schedule(cb)
            return
        end

        last_size = size
        if tries >= 50 then  -- 超时
            timer:close()
            vim.schedule(cb)
        end
    end)
end
```

### 10.2 历史记录限制

```lua
local max_items = cfg.history.max_items or 500

-- 超过限制时移除最旧的记录
while #items > max_items do
    table.remove(items)
end
```

### 10.3 原子写入

```lua
local function write_json_atomic(path, data)
    local temp_path = path .. ".tmp." .. tostring(os.time())
    local json_str = vim.json.encode(data)

    -- 写入临时文件
    io.open(temp_path, "w"):write(json_str):close()

    -- 重命名为目标文件（原子操作）
    os.rename(temp_path, path)
end
```

---

## 11. 总结

S2T.nvim 是一个功能完整的 Neovim 语音转文字插件，其架构设计体现了以下原则：

1. **模块化**：各模块职责清晰，便于维护和扩展
2. **异步优先**：所有耗时操作异步执行，不阻塞 Neovim
3. **多标签页隔离**：Per-Tabpage Session 设计确保状态独立
4. **优雅降级**：高级组件不存在时回退到简单方案
5. **错误处理完善**：完整的错误分类和用户友好的提示

---

*文档版本: 1.0*
*最后更新: 2024-01-23*
