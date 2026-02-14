# S2T.nvim 性能瓶颈分析报告

[English](performance-analysis.md) | [中文](performance-analysis.zh.md)

## 概述

本报告对 S2T.nvim 插件的性能瓶颈进行了全面分析，涵盖了从录音到最终文本输出的完整数据流。

## 系统架构概览

```mermaid
flowchart TB
    subgraph User["用户交互层"]
        A[":S2TRecord 命令"]
        B["UI 反馈"]
    end

    subgraph Orchestrator["编排层 (Lua)"]
        C["orchestrator.toggle_record()"]
        D["状态管理"]
        E["wait_for_file_stable()"]
    end

    subgraph Recording["录音层"]
        F["SoX 进程"]
        G["WAV 文件"]
    end

    subgraph Transcription["转写层"]
        H["Python Bridge 进程"]
        I["WebSocket 连接"]
        J["Doubao ASR 服务"]
    end

    subgraph AI["AI 处理层"]
        K["文本预处理"]
        L["DeepSeek/MiniMax API"]
        M["文本后处理"]
    end

    subgraph Storage["存储层"]
        N["history.json"]
        O["音频文件"]
    end

    A --> C
    C --> F
    F --> G
    G --> E
    E -->|"80ms × 30次轮询"| H
    H --> I
    I --> J
    J -->|"部分结果"| B
    J -->|"最终结果"| K
    K --> L
    L --> M
    M --> N
    G --> O
    M --> B
```

## 性能瓶颈详细分析

### 1. 录音结束到转写开始的延迟

#### 问题描述

```mermaid
sequenceDiagram
    participant User as 用户
    participant Orch as Orchestrator
    participant SoX as SoX 进程
    participant FS as 文件系统
    participant Bridge as Python Bridge

    User->>Orch: 停止录音
    Orch->>SoX: SIGTERM
    SoX->>FS: 写入 WAV 文件

    loop wait_for_file_stable (最多 30 × 80ms = 2.4s)
        Orch->>FS: fs_stat 检查文件大小
        FS-->>Orch: 返回文件大小
        Note over Orch: 等待文件大小稳定
    end

    Orch->>Bridge: 启动转写
```

#### 代码分析

**文件**: `lua/s2t/core/orchestrator.lua:139-158`

```lua
function wait_for_file_stable(path, cb)
  local tries = 0
  local last_size = -1
  local timer = uv.new_timer()
  timer:start(0, 80, function()  -- 80ms 轮询间隔
    tries = tries + 1
    local stat = uv.fs_stat(path)
    local size = stat and stat.size or -1
    if size > 0 and size == last_size then
      stop_timer(timer)
      vim.schedule(cb)
      return
    end
    last_size = size
    if tries >= 30 then  -- 最多等待 2.4 秒
      stop_timer(timer)
      vim.schedule(cb)
    end
  end)
end
```

#### 瓶颈点

| 指标 | 当前值 | 问题 |
|------|--------|------|
| 轮询间隔 | 80ms | 理想情况下最少需要 160ms (2次检查) |
| 最大等待次数 | 30次 | 最坏情况需要 2.4 秒 |
| 检测逻辑 | 仅检查大小变化 | 无法区分写入完成和暂停 |

#### 优化建议

1. **使用 inotify/FSEvents 监听文件**
   - Linux: `inotify` 监听 `IN_CLOSE_WRITE`
   - macOS: `FSEvents` 或 `kqueue`

2. **减少轮询间隔到 50ms**
   - 最佳情况延迟降至 100ms

3. **添加 SoX 退出码检查**
   - 确认 SoX 正常退出后立即开始转写

---

### 2. Python Bridge 启动延迟

#### 问题描述

```mermaid
flowchart LR
    subgraph Startup["Python 启动阶段"]
        A["spawn python3"] --> B["加载解释器"]
        B --> C["导入模块"]
        C --> D["解析参数"]
    end

    subgraph Imports["模块导入 (约 200-500ms)"]
        E["ssl"]
        F["gzip"]
        G["wave"]
        H["socket"]
    end

    C --> E
    C --> F
    C --> G
    C --> H
```

#### 代码分析

**文件**: `lua/s2t/bridge/doubao_bridge.py:1-18`

```python
import argparse
import base64
import gzip        # 压缩库
import hashlib
import json
import os
import select
import socket      # 网络库
import ssl         # SSL 库 - 启动较慢
import struct
import sys
import time
import urllib.parse
import wave        # 音频处理库
```

#### 瓶颈点

| 阶段 | 预估耗时 | 说明 |
|------|----------|------|
| Python 解释器启动 | 100-200ms | 冷启动 |
| 标准库导入 | 50-100ms | ssl, socket 等 |
| WebSocket 连接建立 | 200-500ms | 包括 SSL 握手 |

#### 优化建议

1. **Bridge 进程池/常驻进程**
   ```mermaid
   flowchart LR
       A["Neovim 启动"] --> B["预启动 Bridge 进程"]
       B --> C["保持 idle 状态"]
       C -->|"录音完成"| D["通过 stdin 发送任务"]
       D --> E["处理完成"]
       E --> C
   ```

2. **使用编译型语言重写 Bridge**
   - Rust/Go 实现启动时间 < 10ms
   - 单二进制文件，无依赖

3. **延迟加载模块**
   ```python
   # 仅在需要时导入
   def read_wav_pcm(path):
       import wave  # 延迟导入
       ...
   ```

---

### 3. WebSocket 数据传输延迟

#### 问题描述

```mermaid
sequenceDiagram
    participant Bridge as Python Bridge
    participant WS as WebSocket
    participant Server as Doubao Server

    Bridge->>WS: 连接请求
    WS->>Server: SSL 握手
    Server-->>WS: 握手完成
    WS-->>Bridge: 连接建立 (~300ms)

    Bridge->>Server: 发送配置 JSON

    loop 每 200ms 发送一个音频片段
        Bridge->>Server: 音频片段 (gzip 压缩)
        Note over Bridge: time.sleep(segment_ms/1000)
        Server-->>Bridge: 部分识别结果
    end

    Server-->>Bridge: 最终结果
```

#### 代码分析

**文件**: `lua/s2t/bridge/doubao_bridge.py:436-462`

```python
for idx, seg in enumerate(segments):
    is_last = idx == (len(segments) - 1)
    # ... 发送音频片段 ...

    # 轮询接收部分结果 (仅 20ms)
    poll_deadline = time.time() + 0.02
    while time.time() < poll_deadline:
        msg = ws.recv_message(0.0)
        # ...

    if not is_last:
        time.sleep(args.segment_ms / 1000.0)  # 默认 200ms
```

#### 瓶颈点

| 参数 | 当前值 | 影响 |
|------|--------|------|
| `segment_ms` | 200ms | 10秒音频需要 50 个片段 |
| 发送间隔 | segment_ms | 串行发送，无法利用并行 |
| 轮询超时 | 20ms | 可能错过部分结果 |

#### 优化建议

1. **减小 segment_ms 到 100ms**
   - 更快获得部分结果
   - 需要测试服务器兼容性

2. **异步发送和接收**
   ```python
   # 使用 asyncio 实现真正的并发
   async def send_and_receive():
       send_task = asyncio.create_task(send_all_segments())
       recv_task = asyncio.create_task(receive_results())
       await asyncio.gather(send_task, recv_task)
   ```

3. **调整 GZIP 压缩级别**
   ```python
   # 当前使用默认压缩 (level=9)
   compressed = gzip.compress(seg)

   # 优化: 使用较低压缩级别
   compressed = gzip.compress(seg, compresslevel=1)  # 更快
   ```

---

### 4. AI 文本处理延迟

#### 问题描述

```mermaid
flowchart TB
    subgraph Preprocess["预处理 (同步)"]
        A["原始文本"] --> B["编程术语检测"]
        B --> C["术语纠正 (vim.fn.substitute)"]
        C --> D["文本清理"]
    end

    subgraph API["API 调用"]
        E["构建请求体"] --> F["curl 子进程"]
        F --> G["等待响应 (最长 120s)"]
    end

    subgraph Postprocess["后处理"]
        H["清理模型输出"]
        I["检查输出长度"]
        J["可能触发重试"]
    end

    D --> E
    G --> H
    H --> I
    I -->|"输出过长"| J
    J -->|"strict retry"| F
```

#### 代码分析

**文件**: `lua/s2t/ai/deepseek.lua:263-278`

```lua
function M.correct(text)
  local out = text or ""

  -- 瓶颈1: 多次 vim.fn.substitute 调用
  for wrong, correct in pairs(PHONETIC_TERM_MAPPINGS) do
    out = sub(out, "\\c\\V" .. esc_v(wrong), correct)  -- ~117 次调用
  end

  for _, term in ipairs(CASE_SENSITIVE_TERMS) do
    out = sub(out, "\\c\\<\\V" .. esc_v(term) .. "\\>", term)  -- ~57 次调用
  end

  out = correct_common_patterns(out)

  return out
end
```

**文件**: `lua/s2t/ai/deepseek.lua:381-426`

```lua
local function maybe_retry_strict(raw, usage)
  -- ...
  if is_non_expansion_task(task) then
    local ratio = (#cleaned) / math.max(1, #pre)
    if ratio > 1.3 then
      -- 触发额外的 API 调用
      request_once(cfg, strict_body, {
        on_success = function(raw2, usage2)
          -- 再次处理
        end,
        on_error = function()
          finish_ok(cleaned, usage)  -- 降级处理
        end,
      })
      return
    end
  end
end
```

#### 瓶颈点

| 阶段 | 预估耗时 | 说明 |
|------|----------|------|
| 术语纠正 | 50-100ms | 174 次 substitute 调用 |
| API 请求 | 1-5s | 网络延迟 + 模型推理 |
| 重试机制 | +1-5s | 输出过长时触发 |

#### 优化建议

1. **批量正则替换**
   ```lua
   -- 使用 Lua 原生模式或预编译正则
   local compiled_patterns = {}
   for wrong, correct in pairs(PHONETIC_TERM_MAPPINGS) do
       table.insert(compiled_patterns, {wrong, correct})
   end
   -- 一次遍历完成所有替换
   ```

2. **并行文本处理和 API 预热**
   ```mermaid
   flowchart LR
       A["转写完成"] --> B["术语纠正"]
       A --> C["预热 API 连接"]
       B --> D["等待 API 就绪"]
       C --> D
       D --> E["发送请求"]
   ```

3. **流式响应处理**
   ```lua
   -- 使用 SSE 获取流式响应
   -- 可以更早显示部分结果
   body.stream = true
   ```

---

### 5. UI 渲染性能

#### 问题描述

```mermaid
flowchart TB
    subgraph Timer["定时器 (100ms 间隔)"]
        A["uv.new_timer()"]
        A -->|"每 100ms"| B["vim.schedule()"]
    end

    subgraph UI["UI 更新"]
        B --> C["更新录音时间"]
        B --> D["更新部分识别文本"]
        C --> E["nvim_buf_set_lines"]
        D --> E
    end

    E -->|"触发重绘"| F["Neovim 渲染"]
```

#### 代码分析

**文件**: `lua/s2t/core/orchestrator.lua:263-277`

```lua
state.recording_timer = uv.new_timer()
state.recording_timer:start(0, 100, function()  -- 100ms 更新间隔
  if not state.recording then
    return
  end
  local elapsed = (uv.hrtime() - state.recording.started_at) / 1e9
  if state.recording_ui and state.recording_ui.update then
    vim.schedule(function()  -- 每次都调用 vim.schedule
      state.recording_ui.update(elapsed, state.recording.path)
    end)
  end
end)
```

**文件**: `lua/s2t/ui/nui/progress.lua:5-9`

```lua
local function set_lines(bufnr, lines)
  vim.api.nvim_buf_set_option(bufnr, "modifiable", true)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)  -- 全量替换
  vim.api.nvim_buf_set_option(bufnr, "modifiable", false)
end
```

#### 瓶颈点

| 问题 | 影响 | 说明 |
|------|------|------|
| 频繁 vim.schedule | CPU 占用 | 每 100ms 一次调度 |
| 全量替换 buffer | 不必要的重绘 | 仅时间变化时也全量更新 |
| 多次 API 调用 | 性能损耗 | set_option 调用过多 |

#### 优化建议

1. **增量更新 buffer**
   ```lua
   -- 仅更新变化的行
   local function update_time_line(bufnr, time_str)
     vim.api.nvim_buf_set_lines(bufnr, 1, 2, false, {time_str})
   end
   ```

2. **降低更新频率**
   ```lua
   -- 500ms 更新一次足够
   state.recording_timer:start(0, 500, function()
   ```

3. **合并 API 调用**
   ```lua
   vim.api.nvim_buf_call(bufnr, function()
     vim.cmd('setlocal modifiable')
     vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
     vim.cmd('setlocal nomodifiable')
   end)
   ```

---

### 6. 历史记录存储性能

#### 问题描述

```mermaid
flowchart LR
    subgraph Read["读取操作"]
        A["M.list()"] --> B["read_all()"]
        B --> C["fs.read_json()"]
        C --> D["解析全部 JSON"]
        D --> E["table.sort()"]
    end

    subgraph Write["写入操作"]
        F["M.add()"] --> G["read_all()"]
        G --> H["修改数组"]
        H --> I["write_all()"]
        I --> J["序列化全部 JSON"]
        J --> K["原子写入"]
    end
```

#### 代码分析

**文件**: `lua/s2t/store/history.lua:30-37`

```lua
function M.list()
  local cfg = require("s2t.config").get()
  local items = read_all(cfg)  -- 每次都读取整个文件
  table.sort(items, function(a, b)  -- 每次都排序
    return (a.timestamp or 0) > (b.timestamp or 0)
  end)
  return items
end
```

#### 瓶颈点

| 操作 | 复杂度 | 500 条记录时影响 |
|------|--------|------------------|
| 读取 JSON | O(n) | 解析 ~100KB |
| 排序 | O(n log n) | ~4500 次比较 |
| 写入 JSON | O(n) | 序列化 ~100KB |

#### 优化建议

1. **添加内存缓存**
   ```lua
   local cache = nil
   local cache_mtime = 0

   function M.list()
     local stat = uv.fs_stat(cfg.paths.history_file)
     if cache and stat.mtime.sec == cache_mtime then
       return cache
     end
     cache = read_all(cfg)
     cache_mtime = stat.mtime.sec
     return cache
   end
   ```

2. **使用 SQLite**
   ```mermaid
   flowchart LR
       A["history.db"] --> B["索引查询"]
       B --> C["分页加载"]
       C --> D["增量更新"]
   ```

3. **延迟写入**
   ```lua
   -- 批量写入，减少磁盘 IO
   local pending_writes = {}
   local write_timer = nil

   function M.add(item)
     table.insert(pending_writes, item)
     if not write_timer then
       write_timer = vim.defer_fn(flush_writes, 1000)
     end
   end
   ```

---

## 整体延迟分析

### 典型使用场景的延迟分解

```mermaid
gantt
    title 10秒录音的完整处理流程
    dateFormat X
    axisFormat %s

    section 录音阶段
    用户录音        :a1, 0, 10000

    section 文件就绪
    wait_for_file_stable :a2, 10000, 10160

    section Bridge 启动
    Python 启动     :a3, 10160, 10360
    模块导入        :a4, 10360, 10460

    section WebSocket
    连接建立        :a5, 10460, 10760
    发送配置        :a6, 10760, 10780

    section 音频传输
    发送音频片段    :a7, 10780, 20780

    section ASR 处理
    等待最终结果    :a8, 20780, 21780

    section AI 处理 (可选)
    预处理          :a9, 21780, 21880
    API 调用        :a10, 21880, 24880
    后处理          :a11, 24880, 24930

    section UI 完成
    显示结果        :a12, 24930, 25000
```

### 延迟汇总表

| 阶段 | 最佳情况 | 典型情况 | 最差情况 |
|------|----------|----------|----------|
| 录音后文件就绪 | 160ms | 320ms | 2400ms |
| Python Bridge 启动 | 200ms | 300ms | 500ms |
| WebSocket 连接 | 200ms | 300ms | 1000ms |
| 音频传输 (10s) | 10000ms | 10000ms | 12000ms |
| ASR 处理 | 500ms | 1000ms | 3000ms |
| AI Polish (可选) | 1500ms | 3000ms | 10000ms |
| **总计 (无 AI)** | **11060ms** | **11920ms** | **18900ms** |
| **总计 (有 AI)** | **12560ms** | **14920ms** | **28900ms** |

---

## 优化优先级建议

### 优先级矩阵

**说明**: 优先级基于对**核心流程**（录音→转写→确认）的实际影响

| 优化项 | 实现难度 | 对主流程影响 | 优先级 | 备注 |
|--------|----------|----------|--------|------|
| 减小 `segment_ms` | ⭐ 很低 | ⭐⭐⭐⭐⭐ 很高 | 🔴 **P0** | 更快显示部分结果 |
| 调整轮询间隔 | ⭐ 很低 | ⭐⭐⭐⭐ 高 | 🔴 **P0** | 减少文件就绪等待 |
| UI 增量更新 | ⭐⭐ 低 | ⭐⭐⭐⭐ 高 | 🔴 **P0** | 降低录音 UI 刷新频率 |
| 流式 API 响应 | ⭐⭐⭐ 中等 | ⭐⭐⭐⭐⭐ 很高 | 🟠 **P1** | 大幅加快 Polish 流程 |
| 批量正则替换 | ⭐⭐ 低 | ⭐⭐⭐ 中等 | 🟠 **P1** | 加快文本预处理 |
| Bridge 常驻进程 | ⭐⭐⭐ 中等 | ⭐⭐⭐⭐⭐ 很高 | 🟡 **P2** | 消除 Python 冷启动 |
| inotify 监听 | ⭐⭐⭐ 中等 | ⭐⭐ 低 | 🟡 **P2** | 仅优化 50-100ms |
| SQLite 存储 | ⭐⭐⭐⭐ 高 | ⭐ 无影响 | 🔵 **P3** | 仅用于历史管理 |
| 历史记录缓存 | ⭐⭐ 低 | ⭐ 无影响 | 🔵 **P3** | 仅在手动打开历史窗口时有用 |
| Rust/Go Bridge | ⭐⭐⭐⭐⭐ 很高 | ⭐⭐⭐⭐ 高 | 🔵 **P3** | 重大投入，长期考虑 |

### 建议实施顺序

#### 🔴 P0 优先级 - 立即实施 (1-2 小时)

这些优化**直接影响主流程**，性能提升显著，实现简单：

1. **减小 `segment_ms` 到 100ms**
   - 文件: `lua/s2t/ai/doubao.lua:69`
   - 效果: 音频片段更频繁发送，更快获得部分识别结果
   - 影响: 转写时 UI 更新更及时，用户感受更流畅

2. **调整 `wait_for_file_stable` 轮询间隔到 50ms**
   - 文件: `lua/s2t/core/orchestrator.lua:143`
   - 效果: 减少文件就绪检测延迟 160ms → 100ms
   - 影响: 录音停止到转写开始更快

3. **UI 增量更新，降低更新频率到 500ms**
   - 文件: `lua/s2t/core/orchestrator.lua:268` (100ms → 500ms)
   - 文件: `lua/s2t/ui/nui/progress.lua:45` (全量替换 → 增量更新)
   - 效果: 减少 CPU 占用，更流畅的 UI 体验

#### 🟠 P1 优先级 - 优先实施 (1-2 天)

这些优化需要一定的工作量，但收益很大：

1. **流式 API 响应 (最重要)**
   - 文件: `lua/s2t/ai/deepseek.lua:283`
   - 变更: 添加 `body.stream = true`，改用 SSE 处理
   - 效果: 不再等待完整响应，部分结果立即显示
   - 影响: Polish 流程从 3-5s 缩短到 1-2s

2. **批量正则替换优化术语纠正**
   - 文件: `lua/s2t/text/terms.lua:263-278`
   - 变更: 使用单次遍历替代 174 次 substitute 调用
   - 效果: 术语纠正从 50-100ms 降至 5-10ms
   - 影响: 文本处理阶段更快

#### 🟡 P2 优先级 - 长期计划 (1+ 周)

这些优化工作量大，需要架构调整：

1. **Bridge 常驻进程模式**
   - 问题: Python 启动延迟 200-500ms
   - 方案: Neovim 启动时预启动 Bridge 进程，保持 idle
   - 效果: 消除冷启动，转写瞬间启动
   - 投入: 需要重新设计进程通信

2. **inotify 文件系统监听 (可选)**
   - 问题: wait_for_file_stable 仅节省 50-100ms
   - 方案: 使用 Linux inotify 或 macOS FSEvents
   - 效果: 文件就绪检测更精准
   - 注意: 收益相对有限，优先级较低

#### 🔵 P3 优先级 - 可选优化

这些优化对主流程影响很小，仅在特定场景有用：

1. **历史记录内存缓存**
   - 问题: 历史窗口打开时每次都读磁盘
   - 方案: 添加 mtime 检查，缓存历史列表
   - 效果: 重复打开历史窗口时快 500 倍（50ms → 0.1ms）
   - 注意: **对主流程无影响**，仅在用户手动打开 `:S2THistory` 时有用
   - 建议: 低优先级，可选

2. **SQLite 存储方案**
   - 问题: JSON 全量读写效率低
   - 方案: 迁移到 SQLite，支持索引和分页
   - 效果: 历史管理更高效
   - 注意: **对主流程无影响**，仅优化历史管理

3. **Rust/Go 重写 Bridge**
   - 问题: Python 启动时间长
   - 方案: 用编译型语言实现 WebSocket 客户端
   - 效果: 启动时间从 200-500ms 降至 <10ms
   - 注意: **投入与收益不成比例**，除非是核心痛点

---

## 性能监控建议

### 添加性能指标收集

```lua
-- 在关键路径添加计时
local function with_timing(name, fn)
  local start = uv.hrtime()
  local result = fn()
  local elapsed = (uv.hrtime() - start) / 1e6  -- ms
  log.info("Performance", name, { elapsed_ms = elapsed })
  return result
end
```

### 建议收集的指标

| 指标名称 | 位置 | 说明 |
|----------|------|------|
| `file_stable_wait` | orchestrator | 文件就绪等待时间 |
| `bridge_startup` | doubao | Bridge 启动时间 |
| `ws_connect` | bridge.py | WebSocket 连接时间 |
| `audio_send` | bridge.py | 音频发送总时间 |
| `asr_final_wait` | bridge.py | 等待最终结果时间 |
| `term_correct` | terms | 术语纠正时间 |
| `api_request` | deepseek | API 请求时间 |
| `ui_render` | nui | UI 渲染时间 |

---

## 总结

S2T.nvim 的主要性能瓶颈集中在：

1. **网络延迟** - WebSocket 连接和 API 调用是不可避免的瓶颈
2. **进程启动** - Python Bridge 冷启动开销显著
3. **同步等待** - 文件就绪检测、串行音频发送
4. **全量操作** - JSON 存储的全量读写、UI 的全量刷新

通过实施上述优化建议，预计可以将典型场景的总延迟减少 20-40%，同时提升用户体验的流畅度。
