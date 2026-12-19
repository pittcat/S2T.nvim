-- Explicit user-scope Claude receiver install/update/rotate/uninstall commands.
-- Delegates credential/state/render/Claude CLI work to claude_receiver_hub.py.
local receiver_manager = require("s2t.output.receiver_manager")
local fs = require("s2t.util.fs")

local M = {}

M.TEMPLATE_VERSION = "0.4.1"

local function echo_lines(lines)
  if #lines == 0 then
    return
  end
  vim.api.nvim_echo({ { table.concat(lines, "\n"), "Normal" } }, true, {})
end

function M.echo(lines)
  echo_lines(lines)
end

local function build_subcommand_cmd(subcommand, extra_args, settings)
  settings = settings or receiver_manager.settings()
  local cmd = {
    settings.python,
    settings.hub_script,
    subcommand,
    "--state-file",
    settings.state_file,
  }
  if settings.marketplace_dir and settings.marketplace_dir ~= "" then
    table.insert(cmd, "--marketplace-dir")
    table.insert(cmd, settings.marketplace_dir)
  end
  if settings.claude_config_dir and settings.claude_config_dir ~= "" then
    table.insert(cmd, "--claude-config-dir")
    table.insert(cmd, settings.claude_config_dir)
  end
  if settings.claude_cli and settings.claude_cli ~= "" then
    table.insert(cmd, "--claude-cli")
    table.insert(cmd, settings.claude_cli)
  end
  for _, arg in ipairs(extra_args or {}) do
    table.insert(cmd, arg)
  end
  return settings, cmd
end

local function run_subcommand(subcommand, extra_args)
  local settings, cmd = build_subcommand_cmd(subcommand, extra_args)
  local result = nil
  local ok_sys, proc = pcall(vim.system, cmd, { text = true, timeout = 120000 })
  if not ok_sys or not proc then
    echo_lines({ "S2T Claude 接收端操作失败：无法运行 " .. tostring(cmd[1]) })
    return nil
  end
  local ok_wait, res = pcall(proc.wait, proc, 120000)
  if not ok_wait or not res then
    echo_lines({ "S2T Claude 接收端操作超时" })
    return nil
  end
  result = res
  local lines = {}
  local stdout = vim.trim(result.stdout or "")
  local stderr = vim.trim(result.stderr or "")
  if result.code == 0 then
    if stdout ~= "" then
      for line in stdout:gmatch("[^\r\n]+") do
        table.insert(lines, line)
      end
    end
    if subcommand == "install" or subcommand == "update" then
      table.insert(lines, "已安装/刷新用户作用域插件（对所有项目生效）；已有 Claude 会话需重启后才会加载新插件。")
      table.insert(lines, "Claude 的信任确认由官方 CLI 管理；未修改其他插件或项目设置。")
    elseif subcommand == "rotate" then
      table.insert(lines, "凭据已轮换并刷新安装副本；已有的已加载会话需重启 Claude。")
    elseif subcommand == "uninstall" then
      table.insert(lines, "已卸载用户作用域插件与本地 marketplace；其他插件、设置与状态文件保持不变。")
    end
  else
    table.insert(lines, "S2T Claude 接收端操作失败（exit " .. tostring(result.code) .. "）")
    if stderr ~= "" then
      for line in stderr:gmatch("[^\r\n]+") do
        table.insert(lines, line)
      end
    elseif stdout ~= "" then
      for line in stdout:gmatch("[^\r\n]+") do
        table.insert(lines, line)
      end
    end
  end
  echo_lines(lines)
  return result
end

function M.install(extra_args)
  return run_subcommand("install", extra_args)
end

function M.update(extra_args)
  return run_subcommand("update", extra_args)
end

function M.rotate(extra_args)
  return run_subcommand("rotate", extra_args)
end

function M.uninstall(extra_args)
  return run_subcommand("uninstall", extra_args)
end

function M.install_metadata(settings)
  local market_dir = settings.marketplace_dir
  if not market_dir or market_dir == "" then
    market_dir = fs.join(vim.fn.fnamemodify(settings.state_file, ":h"), "claude-receiver-marketplace")
  end
  local marker = fs.join(market_dir, ".s2t-install.json")
  local info = nil
  if vim.fn.filereadable(marker) == 1 then
    local ok, data = pcall(fs.read_json, marker)
    if ok and type(data) == "table" then
      info = data
    end
  end
  local cfg_dir = settings.claude_config_dir
  if not cfg_dir or cfg_dir == "" then
    cfg_dir = vim.fn.expand("~/.claude")
  else
    cfg_dir = vim.fn.expand(cfg_dir)
  end
  local registry = fs.join(cfg_dir, "plugins", "installed_plugins.json")
  local installed = nil
  if vim.fn.filereadable(registry) == 1 then
    local ok, data = pcall(fs.read_json, registry)
    if ok and type(data) == "table" and type(data.plugins) == "table" then
      local entries = data.plugins["s2t-claude-receiver@s2t-local"]
      if type(entries) == "table" and #entries > 0 then
        installed = entries[#entries]
      end
    end
  end
  local installed_marker = nil
  if type(installed) == "table" then
    local install_path = installed.installPath or installed.install_path
    if type(install_path) == "string" and install_path ~= "" then
      local path = fs.join(install_path, ".s2t-install.json")
      if vim.fn.filereadable(path) == 1 then
        local ok, data = pcall(fs.read_json, path)
        if ok and type(data) == "table" then
          installed_marker = data
        end
      end
    end
  end
  return {
    marketplace_dir = market_dir,
    marker = info,
    installed = installed,
    installed_marker = installed_marker,
    installed_registry = registry,
  }
end

function M.status(settings)
  settings = settings or receiver_manager.settings()
  local meta = M.install_metadata(settings)
  local installed = meta.installed
  if type(installed) ~= "table" then
    return {
      installed = false,
      expected_version = M.TEMPLATE_VERSION,
      needs_update = false,
      reason = "not_installed",
      metadata = meta,
    }
  end
  local install_path = installed.installPath or installed.install_path
  local marker_version = type(meta.installed_marker) == "table"
    and meta.installed_marker.template_version or nil
  local version = marker_version or installed.version
  local needs_update = version ~= M.TEMPLATE_VERSION
  return {
    installed = true,
    install_path = install_path,
    version = version,
    marker_version = marker_version,
    expected_version = M.TEMPLATE_VERSION,
    needs_update = needs_update,
    reason = needs_update and "plugin_version_stale" or "up_to_date",
    metadata = meta,
  }
end

local auto_refresh_running = false

--- Refresh the installed Claude plugin when its template version is stale.
--- Never installs a missing plugin and never touches unrelated configuration.
function M.auto_refresh(opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  if vim.env.S2T_CONFIG_TEST_ISOLATED == "1" and not opts.force then
    return cb({ ok = true, skipped = true, reason = "test_isolated", updated = false })
  end
  if auto_refresh_running then
    return cb({ ok = true, skipped = true, reason = "refresh_in_progress", updated = false })
  end
  local settings = opts.settings or receiver_manager.settings()
  if not settings.enabled then
    return cb({ ok = true, skipped = true, reason = "disabled", updated = false })
  end
  local st = M.status(settings)
  if not st.installed then
    return cb({ ok = true, skipped = true, reason = "not_installed", updated = false, status = st })
  end
  if not st.needs_update then
    return cb({ ok = true, skipped = true, reason = "up_to_date", updated = false, status = st })
  end
  auto_refresh_running = true
  local _, cmd = build_subcommand_cmd("update", opts.extra_args, settings)
  local ok_sys, proc = pcall(vim.system, cmd, { text = true, timeout = 120000 }, function(res)
    vim.schedule(function()
      auto_refresh_running = false
      if res and res.code == 0 then
        cb({
          ok = true,
          updated = true,
          from_version = st.version,
          to_version = M.TEMPLATE_VERSION,
          result = res,
        })
      else
        local detail = ""
        if res then
          detail = vim.trim((res.stderr or "") .. " " .. (res.stdout or ""))
        end
        cb({
          ok = false,
          updated = false,
          error = "claude_plugin_auto_update_failed",
          detail = detail ~= "" and detail:sub(1, 300) or nil,
          result = res,
        })
      end
    end)
  end)
  if not ok_sys or not proc then
    auto_refresh_running = false
    return cb({
      ok = false,
      updated = false,
      error = "claude_plugin_auto_update_failed",
      detail = "spawn_failed",
    })
  end
end

return M
