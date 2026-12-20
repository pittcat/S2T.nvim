local log = require("s2t.util.log")

local M = {}

local registered = false

local function echo_visible(lines)
  if type(lines) == "string" then
    lines = { lines }
  end
  if type(lines) ~= "table" or #lines == 0 then
    return
  end
  vim.api.nvim_echo({ { table.concat(lines, "\n"), "Normal" } }, true, {})
end

local function sanitize_line(value)
  return vim.trim(tostring(value or ""):gsub("[%c]", " "):gsub("%s+", " "))
end

local function configured_hosts()
  local ok, target_mod = pcall(require, "s2t.core.target")
  if not ok or type(target_mod.tmux_hosts) ~= "function" then
    return {}
  end
  return target_mod.tmux_hosts()
end

local function remote_host_complete(arg_lead)
  local out = {}
  for _, host in ipairs(configured_hosts()) do
    if host.ssh:sub(1, #arg_lead) == arg_lead then
      out[#out + 1] = host.ssh
    end
  end
  return out
end

local function format_remote_result(op, res)
  local host = sanitize_line(res and (res.host_alias or res.ssh or "") or "")
  if not res or res.ok ~= true then
    local code = sanitize_line(res and (res.code or res.error) or "unknown_error")
    local err = sanitize_line(res and res.error or "")
    local msg = string.format("S2T 远端%s失败（%s）：%s", op, host ~= "" and host or "?", code)
    if err ~= "" and err ~= code then
      msg = msg .. " — " .. err
    end
    if res and res.rolled_back then
      msg = msg .. "；已恢复上一版本"
    end
    return { msg }
  end
  if op == "doctor" then
    local sys = res.system or {}
    local inst = res.installed or {}
    local lines = {
      "S2T 远端诊断（只读）：" .. (host ~= "" and host or sanitize_line(res.host or "?")),
      string.format("系统: %s/%s Python=%s tmux=%s",
        sanitize_line(sys.platform or "?"), sanitize_line(sys.machine or "?"),
        sanitize_line(sys.python or "?"), sanitize_line(sys.tmux or "未检测到")),
      string.format("接收端安装: %s 模板=%s 扩展=%s 包摘要=%s",
        inst.installed and "已安装" or "未安装", sanitize_line(inst.template_version or "-"),
        sanitize_line(inst.extension_version or "-"), sanitize_line(inst.package_digest or "-")),
      string.format("文件与权限: 私有=%s helper=%s hub_binary=%s",
        inst.files_private and "是" or "否",
        inst.helper_present and "存在" or "缺失",
        inst.hub_binary_present and "存在" or "缺失"),
      string.format("Hub: 状态文件=%s 健康=%s 后端=%s 能力=%s",
        inst.hub_state_present and "存在" or "缺失",
        inst.hub_healthy and "可达" or "未运行",
        sanitize_line(inst.hub_backend or "-"),
        sanitize_line(type(inst.hub_capabilities) == "table" and table.concat(inst.hub_capabilities, ",") or "无")),
      string.format("客户端: Claude插件=%s Pi扩展=%s OMP扩展=%s 需重启=%s",
        inst.claude_plugin and "已安装" or "未安装",
        inst.pi_extension and "已安装" or "未安装",
        inst.omp_extension and "已安装" or "未安装",
        res.restart_required and "是" or "否"),
    }
    return lines
  end
  if op == "uninstall" then
    if res.uninstalled == false then
      return { string.format("S2T 远端卸载：%s 未安装", host ~= "" and host or "?") }
    end
    local lines = {
      string.format("S2T 远端卸载完成：%s", host ~= "" and host or "?"),
      string.format("状态保留=%s 凭据保留=%s Hub已停止=%s",
        res.state_preserved and "是" or "否",
        res.credentials_preserved and "是" or "否",
        res.hub_shutdown and "是" or "否"),
    }
    if type(res.warnings) == "table" and #res.warnings > 0 then
      lines[#lines + 1] = "警告: " .. sanitize_line(table.concat(res.warnings, ","))
    end
    return lines
  end
  local label = op == "install" and "安装" or "更新"
  local lines = {
    string.format("S2T 远端%s成功：%s", label, host ~= "" and host or "?"),
    string.format("模板=%s 扩展=%s 平台=%s/%s 包摘要=%s",
      sanitize_line(res.template_version or "-"), sanitize_line(res.extension_version or "-"),
      sanitize_line(res.platform or "-"), sanitize_line(res.arch or "-"),
      sanitize_line(res.package_digest or "-")),
    string.format("凭据复用=%s 需重启客户端会话=%s",
      res.secrets_preserved and "是" or "否", res.restart_required and "是" or "否"),
  }
  if res.updated_from and res.updated_from ~= "" then
    lines[#lines + 1] = "更新自: " .. sanitize_line(res.updated_from)
  end
  return lines
end

local function split_command_args(raw)
  local args = {}
  local current = {}
  local quote = nil
  local escaped = false
  for i = 1, #(raw or "") do
    local ch = raw:sub(i, i)
    if escaped then
      table.insert(current, ch)
      escaped = false
    elseif ch == "\\" then
      escaped = true
    elseif quote then
      if ch == quote then
        quote = nil
      else
        table.insert(current, ch)
      end
    elseif ch == "'" or ch == '"' then
      quote = ch
    elseif ch:match("%s") then
      if #current > 0 then
        table.insert(args, table.concat(current))
        current = {}
      end
    else
      table.insert(current, ch)
    end
  end
  if #current > 0 then
    table.insert(args, table.concat(current))
  end
  return args
end

local function format_memory_result(action, res)
  if action == "list" or action == "review" then
    local rules = type(res.rules) == "table" and res.rules or {}
    if #rules == 0 then
      return { "S2T memory: 没有规则" }
    end
    local lines = { string.format("S2T memory (%d)：", #rules) }
    for _, rule in ipairs(rules) do
      lines[#lines + 1] = string.format("- %s  [%s] rev=%s  %s -> %s",
        sanitize_line(rule.id), sanitize_line(rule.state), sanitize_line(rule.revision),
        sanitize_line(rule.source), sanitize_line(rule.target))
    end
    return lines
  end
  if action == "init" then
    return {
      string.format("S2T memory 已就绪：schema=%s generation=%s",
        sanitize_line(res.schema_version), sanitize_line(res.db_generation)),
    }
  end
  if action == "export" then
    return { string.format("S2T memory 已导出 %s 条规则到 %s",
      sanitize_line(res.rules), sanitize_line(res.path)) }
  end
  if action == "import" then
    local duplicates = type(res.duplicates) == "table" and #res.duplicates or 0
    local conflicts = type(res.conflicts) == "table" and #res.conflicts or 0
    return { string.format("S2T memory 导入%s：可导入=%s 已导入=%s 重复=%d 冲突=%d",
      res.applied and "已应用（待审）" or "预览",
      sanitize_line(res.to_import), sanitize_line(res.imported), duplicates, conflicts) }
  end
  if action == "clear" then
    return { "S2T memory 已清空，库代次=" .. sanitize_line(res.db_generation) }
  end
  if action == "cleanup" then
    return { string.format("S2T memory 清理完成：未审规则=%s 证据=%s 去重记录=%s",
      sanitize_line(res.removed_pending), sanitize_line(res.removed_evidence),
      sanitize_line(res.removed_commits)) }
  end
  if res.rule then
    return { string.format("S2T memory: %s -> %s [%s] rev=%s",
      sanitize_line(res.rule.source), sanitize_line(res.rule.target),
      sanitize_line(res.rule.state), sanitize_line(res.rule.revision)) }
  end
  return { "S2T memory: " .. sanitize_line(action) .. " ok" }
end

local function run_memory_command(raw)
  local argv = split_command_args(raw or "")
  local action = argv[1]
  if not action or action == "help" or action == "--help" then
    echo_visible({
      "S2TMemory init|list [--state S]|review|approve ID|reject ID|disable ID",
      "S2TMemory add --source S --target T [--state pending|active]",
      "S2TMemory edit ID [--source S] [--target T]",
      "S2TMemory delete ID|clear （交互确认）",
      "S2TMemory export PATH|import PATH [--apply]|cleanup",
    })
    return
  end
  if (action == "delete" or action == "clear") and not vim.tbl_contains(argv, "--yes") then
    local message
    if action == "delete" then
      message = "删除规则 " .. sanitize_line(argv[2] or "") .. " 及其关联证据，不可恢复。继续？"
    else
      message = "清空全部规则、证据和去重记录，并更换库代次，不可恢复。继续？"
    end
    if vim.fn.confirm(message, "&Yes\n&No", 2) ~= 1 then
      echo_visible("S2T memory: 已取消")
      return
    end
    argv[#argv + 1] = "--yes"
  end
  local cfg = require("s2t.config").get()
  local client = require("s2t.memory.client")
  client.memory(cfg.memory or {}, argv, function(ok, err, res)
    if not ok then
      echo_visible("S2T memory 失败：" .. sanitize_line(err and err.code or "unknown_error"))
      return
    end
    echo_visible(format_memory_result(action, res))
  end)
end

local function complete_memory(arg_lead)
  local items = {
    "init", "list", "review", "approve", "reject", "disable", "delete", "clear",
    "add", "edit", "export", "import", "cleanup",
  }
  local out = {}
  for _, item in ipairs(items) do
    if item:sub(1, #arg_lead) == arg_lead then
      out[#out + 1] = item
    end
  end
  return out
end

local function make_remote_command(op)
  return function(args)
    local ssh = require("s2t.output.ssh")
    local function run_for(host)
      if not host then
        return
      end
      echo_visible({ string.format("S2T 正在执行远端%s：%s ...", op, sanitize_line(host.alias)) })
      ssh.remote_operation(op, host.ssh, {}, function(res)
        echo_visible(format_remote_result(op, res))
        local ok_n, notify = pcall(require, "s2t.ui.notify")
        if ok_n and type(notify) == "table" then
          local first = format_remote_result(op, res)[1]
          if res and res.ok == true then
            pcall(notify.info, first)
          else
            pcall(notify.error, first)
          end
        end
      end)
    end
    local wanted = vim.trim((args and args.args) or "")
    if wanted ~= "" then
      local found = nil
      for _, host in ipairs(configured_hosts()) do
        if host.ssh == wanted or host.alias == wanted then
          found = host
          break
        end
      end
      if not found then
        echo_visible({ "S2T 远端主机未配置： " .. sanitize_line(wanted) })
        return
      end
      run_for(found)
      return
    end
    ssh.select_host(function(host, err)
      if not host then
        if err == "no_remote_hosts" then
          echo_visible({ "S2T 未配置 SSH 主机（output.tmux.hosts）" })
        elseif err == "canceled" then
          echo_visible({ "S2T 已取消" })
        else
          echo_visible({ "S2T 主机选择失败： " .. tostring(err or "unknown") })
        end
        return
      end
      run_for(host)
    end)
  end
end

function M.register()
  if registered then
    return
  end
  registered = true

  vim.api.nvim_create_user_command("S2TRecord", function()
    require("s2t.core.orchestrator").toggle_record()
  end, { desc = "S2T: start/stop recording and transcribe" })

  vim.api.nvim_create_user_command("S2TTranscribeLast", function()
    require("s2t.core.orchestrator").transcribe_last()
  end, { desc = "S2T: transcribe last audio file" })

  vim.api.nvim_create_user_command("S2TCancel", function()
    require("s2t.core.orchestrator").cancel()
  end, { desc = "S2T: cancel recording/transcribing" })

  vim.api.nvim_create_user_command("S2THistory", function()
    require("s2t.ui.fzf").show_history()
  end, { desc = "S2T: show transcription history" })

  vim.api.nvim_create_user_command("S2TPolish", function(opts)
    local explicit_range = nil
    if opts and opts.range == 2 and opts.line1 and opts.line2 then
      local bufnr = vim.api.nvim_get_current_buf()
      local vm = vim.fn.visualmode()
      local lt, gt = vim.fn.getpos("'<"), vim.fn.getpos("'>")
      local line2_text = vim.api.nvim_buf_get_lines(bufnr, opts.line2 - 1, opts.line2, false)[1] or ""
      if vm == "V" or lt[2] == 0 or gt[2] == 0 then
        explicit_range = {
          bufnr = bufnr,
          start_row = opts.line1 - 1,
          start_col = 0,
          end_row = opts.line2 - 1,
          end_col = #line2_text,
        }
      else
        local end_row = math.max(0, (gt[2] or opts.line2) - 1)
        local end_line = vim.api.nvim_buf_get_lines(bufnr, end_row, end_row + 1, false)[1] or ""
        local end_col = math.min(tonumber(gt[3]) or #end_line, #end_line)
        explicit_range = {
          bufnr = bufnr,
          start_row = math.max(0, (lt[2] or opts.line1) - 1),
          start_col = math.max(0, (lt[3] or 1) - 1),
          end_row = end_row,
          end_col = end_col,
        }
      end
    end
    require("s2t.core.orchestrator").polish_interactive(explicit_range)
  end, { range = true, desc = "S2T: polish/transform text via DeepSeek" })

  vim.api.nvim_create_user_command("S2TLogs", function()
    require("s2t.ui.fzf").view_logs()
  end, { desc = "S2T: view logs" })

  vim.api.nvim_create_user_command("S2TConfig", function()
    require("s2t.ui.config").open()
  end, { desc = "S2T: configure credentials and settings" })

  vim.api.nvim_create_user_command("S2TTarget", function()
    require("s2t.ui.fzf.targets").show()
  end, { desc = "S2T: bind a Claude Code/Pi/OMP cmux target for this tab" })

  vim.api.nvim_create_user_command("S2TTargetInfo", function()
    require("s2t.ui.fzf.targets").info()
  end, { desc = "S2T: show cmux target binding for this tab" })

  vim.api.nvim_create_user_command("S2TTargetClear", function()
    require("s2t.ui.fzf.targets").clear()
  end, { desc = "S2T: clear cmux target binding for this tab" })

  vim.api.nvim_create_user_command("S2TDoctor", function()
    require("s2t.core.doctor").show()
  end, { desc = "S2T: read-only receiver/cmux diagnostics" })

  vim.api.nvim_create_user_command("S2TMemory", function(opts)
    run_memory_command(opts and opts.args or "")
  end, {
    nargs = "*",
    complete = complete_memory,
    desc = "S2T: manage local personal terminology memory",
  })

  vim.api.nvim_create_user_command("S2TClaudeInstall", function()
    require("s2t.core.claude_install").install()
  end, { desc = "S2T: one-time user-scope Claude receiver plugin install" })

  vim.api.nvim_create_user_command("S2TClaudeUpdate", function()
    require("s2t.core.claude_install").update()
  end, { desc = "S2T: refresh installed Claude receiver plugin copy" })

  vim.api.nvim_create_user_command("S2TClaudeRotate", function()
    require("s2t.core.claude_install").rotate()
  end, { desc = "S2T: rotate receiver credentials and refresh installed copy" })

  vim.api.nvim_create_user_command("S2TClaudeUninstall", function()
    require("s2t.core.claude_install").uninstall()
  end, { desc = "S2T: uninstall user-scope Claude receiver plugin" })

  vim.api.nvim_create_user_command("S2TPiInstall", function()
    require("s2t.core.agent_extensions").command("pi", "install")
  end, { desc = "S2T: install Pi receiver extension (requires Go hub)" })

  vim.api.nvim_create_user_command("S2TPiUninstall", function()
    require("s2t.core.agent_extensions").command("pi", "uninstall")
  end, { desc = "S2T: disable and remove Pi receiver extension" })

  vim.api.nvim_create_user_command("S2TOmpInstall", function()
    require("s2t.core.agent_extensions").command("omp", "install")
  end, { desc = "S2T: install OMP receiver extension (requires Go hub)" })

  vim.api.nvim_create_user_command("S2TOmpUninstall", function()
    require("s2t.core.agent_extensions").command("omp", "uninstall")
  end, { desc = "S2T: disable and remove OMP receiver extension" })

  local function register_remote(name, op, desc)
    vim.api.nvim_create_user_command(name, make_remote_command(op), {
      nargs = "?",
      complete = function(arg_lead)
        return remote_host_complete(arg_lead)
      end,
      desc = desc,
    })
  end
  register_remote("S2TRemoteInstall", "install", "S2T: install receiver on a configured SSH tmux host")
  register_remote("S2TRemoteUpdate", "update", "S2T: update receiver on a configured SSH tmux host")
  register_remote("S2TRemoteDoctor", "doctor", "S2T: read-only diagnostics for a configured SSH tmux host")
  register_remote("S2TRemoteUninstall", "uninstall", "S2T: uninstall owned receiver files on a configured SSH tmux host")

  vim.api.nvim_create_user_command("S2TDebugOn", function()
    log.enable_debug()
    require("s2t.ui.notify").info("S2T debug enabled")
  end, { desc = "S2T: enable debug logging" })

  vim.api.nvim_create_user_command("S2TDebugOff", function()
    log.disable_debug()
    require("s2t.ui.notify").info("S2T debug disabled")
  end, { desc = "S2T: disable debug logging" })

  vim.api.nvim_create_user_command("S2TTraceOn", function()
    log.enable_trace()
    require("s2t.ui.notify").info("S2T trace enabled")
  end, { desc = "S2T: enable trace logging" })

  vim.api.nvim_create_user_command("S2TTraceOff", function()
    log.disable_trace()
    require("s2t.ui.notify").info("S2T trace disabled")
  end, { desc = "S2T: disable trace logging" })
end

return M
