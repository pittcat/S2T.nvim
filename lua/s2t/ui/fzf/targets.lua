local target = require("s2t.core.target")
local cmux = require("s2t.output.cmux")
local notify = require("s2t.ui.notify")

local M = {}

local function has_fzf()
  return pcall(require, "fzf-lua")
end

local function parse_line(line)
  if type(line) ~= "string" then
    return nil
  end
  return line:match("^(%S+)\t")
end

local function candidate_line(candidate)
  local label = candidate.label or cmux.format_label(candidate)
  if not candidate.visible and candidate.reason then
    label = label .. " [" .. cmux.hidden_reason_text(candidate.reason) .. "]"
  end
  local agent = candidate.agent and candidate.agent ~= "unknown" and (" · " .. candidate.agent) or ""
  local status = candidate.session_status and candidate.session_status ~= "unknown"
      and (" · " .. candidate.session_status) or ""
  return string.format("%s\t%s%s%s", candidate.surface_id, label, agent, status)
end

local function candidate_preview(candidate)
  local lines = {
    "工作区: " .. tostring(candidate.workspace_title or ""),
    "终端: " .. tostring(candidate.surface_title or ""),
    "短标识: " .. tostring(candidate.short_id or ""),
    "类型: " .. tostring(candidate.agent or "unknown"),
  }
  if candidate.session_id then
    lines[#lines + 1] = "会话标识: " .. tostring(candidate.session_id)
  end
  if candidate.session_status then
    lines[#lines + 1] = "会话状态: " .. tostring(candidate.session_status)
  end
  if candidate.visible then
    lines[#lines + 1] = "可见性: 可见"
  else
    lines[#lines + 1] = "可见性: 隐藏（" .. cmux.hidden_reason_text(candidate.reason) .. "）"
  end
  lines[#lines + 1] = "完整 Surface UUID: " .. tostring(candidate.surface_id)
  lines[#lines + 1] = "完整 Workspace UUID: " .. tostring(candidate.workspace_id)
  return table.concat(lines, "\n")
end

function M.show()
  if not cmux.is_enabled() then
    notify.info("cmux integration is disabled (output.cmux.enabled=false)")
    return
  end
  if not has_fzf() then
    notify.error("fzf-lua not installed")
    return
  end
  local fzf = require("fzf-lua")
  local origin_tab = vim.api.nvim_get_current_tabpage()

  target.list_candidates({ tabpage = origin_tab }, function(res)
    if not res.ok then
      notify.error("Failed to read cmux targets: " .. tostring(res.error or "unknown"))
      return
    end
    local candidates = res.candidates or {}
    if #candidates == 0 then
      notify.warn("No Claude Code / Codex cmux targets found")
      return
    end
    local by_id = {}
    local lines = {}
    for _, candidate in ipairs(candidates) do
      by_id[candidate.surface_id] = candidate
      lines[#lines + 1] = candidate_line(candidate)
    end
    if #lines == 0 then
      notify.warn("No Claude Code / Codex cmux targets found")
      return
    end
    fzf.fzf_exec(lines, {
      prompt = "S2T Target> ",
      fzf_opts = {
        ["--with-nth"] = "2..",
        ["--delimiter"] = "\t",
        ["--no-multi"] = true,
      },
      preview = function(selected)
        local sid = parse_line(selected and selected[1])
        local candidate = sid and by_id[sid]
        if not candidate then
          return "No target"
        end
        return candidate_preview(candidate)
      end,
      actions = {
        ["default"] = function(selected)
          local sid = parse_line(selected and selected[1])
          local candidate = sid and by_id[sid]
          if not candidate then
            return
          end
          local bound, err = target.bind(origin_tab, candidate)
          if not bound then
            notify.error("Failed to bind target: " .. tostring(err or "invalid_target"))
            return
          end
          local suffix = ""
          if not candidate.visible then
            suffix = string.format(" [隐藏：%s]", cmux.hidden_reason_text(candidate.reason))
          end
          notify.info("Bound cmux target: " .. bound.label .. suffix)
        end,
      },
    })
  end)
end

function M.info(tabpage)
  target.show_info(tabpage)
end

function M.clear(tabpage)
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  if not cmux.is_enabled() then
    notify.info("cmux integration is disabled (output.cmux.enabled=false)")
    return
  end
  local had = target.clear(tabpage)
  if had then
    notify.info("Cleared cmux target binding for this tab")
  else
    notify.info("No cmux target bound for this tab")
  end
end

return M
