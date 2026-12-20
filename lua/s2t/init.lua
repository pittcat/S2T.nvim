local log = require("s2t.util.log")
local fs = require("s2t.util.fs")

local uv = vim.uv or vim.loop

local M = {}
local sweep_timer = nil

local function maybe_init_memory()
  local cfg = require("s2t.config").get()
  local memory = type(cfg.memory) == "table" and cfg.memory or nil
  if not memory or (memory.mode ~= "observe" and memory.mode ~= "active") then
    return
  end
  vim.schedule(function()
    local ok, client = pcall(require, "s2t.memory.client")
    if ok and client and client.init then
      pcall(client.init, memory, function() end)
    end
  end)
end

function M.bootstrap()
  require("s2t.config").get()
  require("s2t.commands").register()
  require("s2t.init").setup_autocmds()
  maybe_init_memory()
  M.sweep_orphan_audio()
  M.start_sweep_timer()
end

function M.setup(opts)
  require("s2t.config").setup(opts)
  require("s2t.commands").register()
  require("s2t.init").setup_autocmds()
  maybe_init_memory()
  M.sweep_orphan_audio()
  M.start_sweep_timer()
end

-- 找出正在持有（写入）某个文件的进程 pid；无则返回 nil
local function holder_pid(path)
  if vim.fn.executable("lsof") ~= 1 then
    return nil
  end
  local out = vim.fn.system({ "lsof", "-t", "--", path })
  if vim.v.shell_error ~= 0 or not out or out == "" then
    return nil
  end
  return tonumber(vim.split(out, "\n", { trimempty = true })[1])
end

-- 父进程为 pid 1（launchd/init）说明其 nvim 父进程已死 → 孤儿进程
local function is_orphan_pid(pid)
  local out = vim.fn.system({ "ps", "-o", "ppid=", "-p", tostring(pid) })
  if vim.v.shell_error ~= 0 or not out then
    return false
  end
  return tonumber(vim.trim(out)) == 1
end

-- 清理 audio 目录中的孤儿录音文件（启动时 + 定时巡检）：
-- 录音进程（sox）若在 Neovim 退出/崩溃后未被终止，会留下未被任何
-- history 条目引用的 WAV 并持续增长（~115MB/小时），这里统一回收；
-- 若发现持有 WAV 的进程已是孤儿（ppid=1），先杀掉进程再删文件
function M.sweep_orphan_audio()
  local cfg = require("s2t.config").get()
  local audio_dir = cfg.paths and cfg.paths.audio_dir
  if not audio_dir or vim.fn.isdirectory(audio_dir) ~= 1 then
    return
  end

  -- history 条目引用的音频文件保留（save_audio_files=true 时才会写入 audio_path）
  local referenced = {}
  for _, item in ipairs(require("s2t.store.history").list()) do
    if item.audio_path then
      referenced[item.audio_path] = true
    end
  end

  -- 本实例正在录制/转写的文件保留
  local active = {}
  local ok_orch, orch = pcall(require, "s2t.core.orchestrator")
  if ok_orch and orch.active_audio_paths then
    active = orch.active_audio_paths()
  end

  local now = os.time()
  local removed, freed, killed = 0, 0, 0
  local scanner = uv.fs_scandir(audio_dir)
  while scanner do
    local name, ftype = uv.fs_scandir_next(scanner)
    if not name then
      break
    end
    if ftype ~= "file" or not name:match("%.wav$") then
      goto continue
    end
    local path = fs.join(audio_dir, name)
    if referenced[path] or active[path] then
      goto continue
    end

    local holder = holder_pid(path)
    if holder then
      if is_orphan_pid(holder) then
        -- 孤儿录音进程仍在写：先杀进程再删文件（否则删了也占空间）
        local stat = uv.fs_stat(path)
        freed = freed + (stat and stat.size or 0)
        if pcall(uv.kill, holder, "sigkill") then
          killed = killed + 1
        end
        fs.unlink(path)
        removed = removed + 1
      end
      -- holder 存在且父进程活着：另一 nvim 实例正在录音，跳过
    else
      -- 没有进程持有的陈旧文件：按 mtime 兜底删除
      local stat = uv.fs_stat(path)
      local fresh = stat and stat.mtime and (now - stat.mtime.sec) < 120
      if not fresh then
        freed = freed + (stat and stat.size or 0)
        fs.unlink(path)
        removed = removed + 1
      end
    end
    ::continue::
  end

  if removed > 0 then
    log.info("Init", "swept orphan audio files", { removed = removed, killed = killed, freed_bytes = freed })
  end
end

-- 启动定时巡检（audio.sweep_interval_min 分钟一次，0 关闭）
function M.start_sweep_timer()
  if sweep_timer then
    return
  end
  local cfg = require("s2t.config").get()
  local minutes = cfg.audio and cfg.audio.sweep_interval_min or 30
  if not minutes or minutes <= 0 then
    return
  end
  sweep_timer = uv.new_timer()
  sweep_timer:start(minutes * 60000, minutes * 60000, function()
    vim.schedule(function()
      pcall(M.sweep_orphan_audio)
    end)
  end)
end

-- 设置自动命令
function M.setup_autocmds()
  local group = vim.api.nvim_create_augroup("S2T", { clear = true })
  
  -- 监听标签页切换，显示待确认的弹窗
  vim.api.nvim_create_autocmd("TabEnter", {
    group = group,
    pattern = "*",
    callback = function()
      local current_tabpage = vim.api.nvim_get_current_tabpage()
      
      -- 延迟执行，确保 tabpage 切换完成
      vim.schedule(function()
        local orchestrator = require("s2t.core.orchestrator")

        -- 仅在调试/追踪模式下记录日志
        log.debug("Init", "TabEnter", { tabpage = current_tabpage })
        
        -- 显示待确认的弹窗
        orchestrator.show_confirm_for_tabpage(current_tabpage)
      end)
    end,
  })

  -- 关闭标签页时清理该页的 cmux 目标绑定、待确认结果和未提交的远端授权
  vim.api.nvim_create_autocmd("TabClosed", {
    group = group,
    pattern = "*",
    callback = function()
      vim.schedule(function()
        pcall(function()
          require("s2t.core.target").prune_invalid()
        end)
        pcall(function()
          local orch = require("s2t.core.orchestrator")
          if orch.prune_closed_tabs then
            orch.prune_closed_tabs()
          end
        end)
      end)
    end,
  })

  -- Neovim 退出前终止所有未完成的录音/转写/润色任务：
  -- uv.spawn 的子进程不会随 Neovim 退出而终止（与 jobstart 不同），
  -- 不处理的话 sox 会孤儿化并持续录音写入 WAV 文件
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      pcall(function()
        require("s2t.core.orchestrator").shutdown()
      end)
      pcall(function()
        require("s2t.core.jobs").shutdown_all()
      end)
      pcall(function()
        require("s2t.output.dispatch").reset()
      end)
    end,
  })
end

return M
