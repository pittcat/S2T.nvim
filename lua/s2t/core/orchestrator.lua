local recorder = require("s2t.audio.recorder")
local doubao = require("s2t.ai.doubao")
local deepseek = require("s2t.ai.deepseek")
local buffer = require("s2t.util.buffer")
local fs = require("s2t.util.fs")
local log = require("s2t.util.log")
local system_notify = require("s2t.ui.system_notify")
local history = require("s2t.store.history")

local uv = vim.uv or vim.loop

local M = {}

local function text_preview(text, max_len)
  if type(text) ~= "string" then
    return nil
  end
  max_len = max_len or 120
  local one_line = text:gsub("\n", " ")
  if #one_line <= max_len then
    return one_line
  end
  return one_line:sub(1, max_len) .. "…"
end

local origin_ns = vim.api.nvim_create_namespace("s2t-origin")

local function capture_origin()
  local winid = vim.api.nvim_get_current_win()
  local bufnr = vim.api.nvim_get_current_buf()
  local cursor = vim.api.nvim_win_get_cursor(winid)
  local mark_id = vim.api.nvim_buf_set_extmark(bufnr, origin_ns, cursor[1] - 1, cursor[2], { right_gravity = true })
  return { winid = winid, bufnr = bufnr, cursor = cursor, mark_id = mark_id }
end

local function clear_origin(origin)
  if not origin then
    return
  end
  if origin.bufnr and origin.mark_id then
    pcall(vim.api.nvim_buf_del_extmark, origin.bufnr, origin_ns, origin.mark_id)
  end
end

local function resolve_origin_cursor(origin)
  if not origin then
    return nil
  end
  if origin.bufnr and origin.mark_id then
    local ok, pos = pcall(vim.api.nvim_buf_get_extmark_by_id, origin.bufnr, origin_ns, origin.mark_id, {})
    if ok and type(pos) == "table" and pos[1] then
      return { pos[1] + 1, pos[2] }
    end
  end
  return origin.cursor
end

local function goto_origin(origin)
  if not origin then
    return false
  end

  local jumped = false
  if origin.winid and vim.fn.win_gotoid(origin.winid) == 1 then
    jumped = true
  end

  if origin.bufnr and vim.api.nvim_buf_is_valid(origin.bufnr) then
    if not jumped or vim.api.nvim_get_current_buf() ~= origin.bufnr then
      pcall(vim.api.nvim_set_current_buf, origin.bufnr)
    end
  end

  local cursor = resolve_origin_cursor(origin)
  if cursor then
    local line_count = vim.api.nvim_buf_line_count(0)
    local line = math.max(1, math.min(cursor[1], line_count))
    local col = math.max(0, cursor[2] or 0)
    pcall(vim.api.nvim_win_set_cursor, 0, { line, col })
  end

  return true
end

local state = {
  recording = nil,
  recording_timer = nil,
  recording_ui = nil,
  transcribe_ui = nil,
  transcribe_job = nil,
  transcribe_cancelled = false,
  deepseek_ui = nil,
  deepseek_job = nil,
  deepseek_cancelled = false,
  deepseek_origin = nil,
  last_audio_path = nil,
  last_text = nil,
  last_history_id = nil,
  record_origin = nil,
  transcribe_origin = nil,
}

local function stop_timer(timer)
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

local function apply_output(text)
  local cfg = require("s2t.config").get()

  local replaced = false
  if cfg.output.replace_selection then
    replaced = buffer.replace_visual_selection(text)
  end

  if not replaced and cfg.output.insert then
    buffer.insert_at_cursor(text)
  end

  if cfg.output.yank then
    buffer.yank_to_register(cfg.output.yank_register or "+", text)
  end
end

local function paste_to_origin(origin, text)
  if origin then
    goto_origin(origin)
  end

  buffer.insert_at_cursor(text)

  local cfg = require("s2t.config").get()
  if cfg.output.yank then
    buffer.yank_to_register(cfg.output.yank_register or "+", text)
  end
end

local function wait_for_file_stable(path, cb)
  local tries = 0
  local last_size = -1
  local timer = uv.new_timer()
  timer:start(0, 50, function()
    tries = tries + 1
    local stat = uv.fs_stat(path)
    local size = stat and stat.size or -1
    if size > 0 and size == last_size then
      stop_timer(timer)
      vim.schedule(cb)
      return
    end
    last_size = size
    if tries >= 50 then
      stop_timer(timer)
      vim.schedule(cb)
    end
  end)
end

local function close_recording_ui()
  if state.recording_ui and state.recording_ui.close then
    state.recording_ui.close()
  end
  state.recording_ui = nil
end

local function close_transcribe_ui()
  if state.transcribe_ui and state.transcribe_ui.close then
    state.transcribe_ui.close()
  end
  state.transcribe_ui = nil
end

local function close_deepseek_ui()
  if state.deepseek_ui and state.deepseek_ui.close then
    state.deepseek_ui.close()
  end
  state.deepseek_ui = nil
end

local function apply_target(target, text, origin)
  local cfg = require("s2t.config").get()

  local replaced = false
  if target and target.type == "range" then
    local lines = vim.split(text, "\n", { plain = true })
    vim.api.nvim_buf_set_text(
      target.bufnr,
      target.start_row,
      target.start_col,
      target.end_row,
      target.end_col,
      lines
    )
    replaced = true
  elseif target and target.type == "line" then
    vim.api.nvim_buf_set_lines(target.bufnr, target.row, target.row + 1, false, vim.split(text, "\n", { plain = true }))
    replaced = true
  end

  if not replaced then
    paste_to_origin(origin, text)
  elseif cfg.output.yank then
    buffer.yank_to_register(cfg.output.yank_register or "+", text)
  end
end

local function start_recording_ui()
  local ok, ui = pcall(require, "s2t.ui.nui.recording")
  if ok then
    state.recording_ui = ui.open({
      on_stop = function()
        vim.schedule(function()
          M.stop_record_and_transcribe()
        end)
      end,
      on_cancel = function()
        vim.schedule(function()
          M.cancel_recording()
        end)
      end,
    })
  else
    require("s2t.ui.notify").info("S2T recording...")
  end
end

local function start_transcribe_ui()
  local ok, ui = pcall(require, "s2t.ui.nui.progress")
  if ok then
    state.transcribe_ui = ui.open()
  else
    require("s2t.ui.notify").info("S2T transcribing...")
  end
end

function M.stop_record_and_transcribe()
  log.trace("Orchestrator", "stop_record_and_transcribe", {
    has_recording = state.recording ~= nil,
  })

  if not state.recording then
    require("s2t.ui.notify").warn("No active recording.")
    return
  end

  local rec = state.recording
  state.recording = nil
  close_recording_ui()
  stop_timer(state.recording_timer)
  state.recording_timer = nil

  recorder.stop(rec)

  local path = rec.path
  log.info("Orchestrator", "recording stopped for transcription", {
    audio_path = path,
    job_id = rec.job and rec.job.id or nil,
    pid = rec.job and rec.job.pid or nil,
    exit_code = rec.exit_code,
    exit_signal = rec.exit_signal,
    stderr_lines = rec.stderr_lines and #rec.stderr_lines or 0,
  })

  wait_for_file_stable(path, function()
    local stat = uv.fs_stat(path)
    if not stat or stat.size == 0 then
      local details = rec.stderr_lines and table.concat(rec.stderr_lines, "\n") or ""
      close_transcribe_ui()
      clear_origin(state.record_origin)
      state.record_origin = nil
      if vim.fn.has("mac") == 1 then
        require("s2t.ui.notify").error(
          "Recording failed. Check microphone permission for Neovim/Terminal (System Settings → Privacy & Security → Microphone)."
        )
      else
        require("s2t.ui.notify").error("Recording failed. Check sox device/permission.")
      end
      if details ~= "" then
        log.error("Recorder", "recording stderr", { stderr = details })
      end
      return
    end
    log.debug("Orchestrator", "recording file ready", { audio_path = path, size = stat.size })
    M.transcribe_wav(path, { origin = state.record_origin })
    state.record_origin = nil
  end)
end

function M.cancel_recording()
  log.trace("Orchestrator", "cancel_recording", {
    has_recording = state.recording ~= nil,
  })

  if not state.recording then
    require("s2t.ui.notify").warn("No active recording.")
    return
  end

  local rec = state.recording
  state.recording = nil
  close_recording_ui()
  stop_timer(state.recording_timer)
  state.recording_timer = nil

  recorder.stop(rec)

  local path = rec.path
  log.info("Orchestrator", "recording cancelled", {
    audio_path = path,
    job_id = rec.job and rec.job.id or nil,
    pid = rec.job and rec.job.pid or nil,
    exit_code = rec.exit_code,
    exit_signal = rec.exit_signal,
    stderr_lines = rec.stderr_lines and #rec.stderr_lines or 0,
  })

  clear_origin(state.record_origin)
  state.record_origin = nil

  if path and fs.exists(path) then
    fs.unlink(path)
  end

  require("s2t.ui.notify").info("Recording cancelled")
end

function M.toggle_record()
  log.trace("Orchestrator", "toggle_record", {
    has_recording = state.recording ~= nil,
    has_transcribe_job = state.transcribe_job ~= nil,
  })

  if state.transcribe_job then
    require("s2t.ui.notify").warn("S2T is busy (transcribing).")
    return
  end

  if not state.recording then
    state.record_origin = capture_origin()
    local ok, rec = pcall(recorder.start)
    if not ok then
      clear_origin(state.record_origin)
      state.record_origin = nil
      log.error("Orchestrator", "start recording failed", { error = tostring(rec) })
      require("s2t.ui.notify").error(tostring(rec))
      return
    end

    state.recording = rec
    state.last_audio_path = rec.path
    state.last_text = nil

    log.info("Orchestrator", "recording started", {
      audio_path = rec.path,
      job_id = rec.job and rec.job.id or nil,
      pid = rec.job and rec.job.pid or nil,
    })

    start_recording_ui()

    state.recording_timer = uv.new_timer()
    state.recording_timer:start(0, 500, function()
      if not state.recording then
        return
      end
      local elapsed = (uv.hrtime() - state.recording.started_at) / 1e9
      if state.recording_ui and state.recording_ui.update then
        vim.schedule(function()
          state.recording_ui.update(elapsed, state.recording.path)
        end)
      end
    end)
  end
end

function M.transcribe_last()
  if not state.last_audio_path or not fs.exists(state.last_audio_path) then
    require("s2t.ui.notify").warn("No last audio file found.")
    return
  end
  M.transcribe_wav(state.last_audio_path, { origin = capture_origin() })
end

function M.transcribe_wav(path, opts)
  opts = opts or {}
  if state.transcribe_job then
    clear_origin(opts.origin)
    require("s2t.ui.notify").warn("Already transcribing.")
    return
  end

  state.transcribe_origin = opts.origin or capture_origin()

  local stat = uv.fs_stat(path)
  log.info("Orchestrator", "transcription start", {
    audio_path = path,
    size = stat and stat.size or nil,
  })

  state.transcribe_cancelled = false
  start_transcribe_ui()
  if state.transcribe_ui and state.transcribe_ui.set_status then
    state.transcribe_ui.set_status("Starting transcription…")
  end

  local cfg = require("s2t.config").get()

  state.transcribe_job = doubao.transcribe_wav(path, {
    on_status = function(msg)
      log.trace("Orchestrator", "doubao status", { message = msg })
      if state.transcribe_ui and state.transcribe_ui.set_status then
        state.transcribe_ui.set_status(msg)
      end
    end,
    on_partial = function(text)
      log.trace("Orchestrator", "doubao partial", { len = #text, preview = text_preview(text, 80) })
      if state.transcribe_ui and state.transcribe_ui.update_partial then
        state.transcribe_ui.update_partial(text)
      end
    end,
    on_final = function(text, metadata)
      log.info("Orchestrator", "doubao final", { len = #text, preview = text_preview(text, 120) })
      log.trace("Orchestrator", "doubao final metadata", metadata)

      state.last_text = text
      close_transcribe_ui()

      local item = history.add({
        text = text,
        provider = "doubao",
        task_type = "raw",
        language = cfg.doubao.language,
        duration = metadata and metadata.duration or nil,
        audio_path = cfg.audio.save_audio_files and path or nil,
        metadata = metadata,
      })
      state.last_history_id = item and item.id or nil

      state.transcribe_job = nil

      if not cfg.audio.save_audio_files then
        fs.unlink(path)
      end

      log.info("Orchestrator", "transcription finished", {
        len = #text,
        history_id = state.last_history_id,
        saved_audio = cfg.audio.save_audio_files and true or false,
      })

      system_notify.transcription_result(true, { path = path })

      local origin = state.transcribe_origin
      state.transcribe_origin = nil

      local ok_confirm, confirm_mod = pcall(require, "s2t.ui.nui.confirm")
      if ok_confirm then
        local polish_model
        local ok_provider, provider = pcall(require, "s2t.ai.provider")
        local provider_key = ok_provider and provider.get_default_provider() or nil
        if provider_key == "deepseek" and cfg.deepseek and cfg.deepseek.enabled then
          polish_model = string.format("DeepSeek %s", cfg.deepseek.model or "deepseek-coder")
        elseif not provider_key then
          if cfg.deepseek and cfg.deepseek.enabled then
            polish_model = string.format("DeepSeek %s", cfg.deepseek.model or "deepseek-coder")
          end
        end
        local model_info = polish_model and string.format("[polish:%s]", polish_model) or "[polish:unset]"

        local confirm_ui
        confirm_ui = confirm_mod.open({
          title = string.format(" Trans (Enter paste | y copy | p polish | q cancel) %s ", model_info),
          text = text,
          on_accept = function(final_text)
            confirm_ui.close()
            paste_to_origin(origin, final_text)
            clear_origin(origin)
            require("s2t.ui.notify").info("S2T pasted")
          end,
          on_polish = function(final_text)
            confirm_ui.close()
            M._polish_vibe(final_text, { type = "cursor" }, { origin = origin, source_history_id = state.last_history_id })
          end,
          on_cancel = function()
            confirm_ui.close()
            clear_origin(origin)
            require("s2t.ui.notify").info("Canceled")
          end,
        })
        return
      end

      vim.ui.select({ "Paste", "Copy", "Polish", "Cancel" }, { prompt = "Transcription ready (p=polish)> " }, function(choice)
        if choice == "Paste" then
          paste_to_origin(origin, text)
          clear_origin(origin)
          require("s2t.ui.notify").info("S2T pasted")
          return
        end

        if choice == "Copy" then
          buffer.yank_to_register("+", text)
          clear_origin(origin)
          require("s2t.ui.notify").info("Copied to clipboard")
          return
        end

        if choice == "Polish" then
          M._polish_vibe(text, { type = "cursor" }, { origin = origin, source_history_id = state.last_history_id })
          return
        end

        clear_origin(origin)
        require("s2t.ui.notify").info("Canceled")
      end)
    end,
    on_error = function(err)
      state.transcribe_job = nil
      close_transcribe_ui()
      if state.transcribe_cancelled then
        clear_origin(state.transcribe_origin)
        state.transcribe_origin = nil
        return
      end
      clear_origin(state.transcribe_origin)
      state.transcribe_origin = nil
      log.error("Orchestrator", "transcription error", { error = tostring(err) })
      require("s2t.ui.notify").error(tostring(err))
      system_notify.transcription_result(false, { path = path, error = err })
    end,
  })
end

function M.polish_interactive()
  if state.deepseek_job or state.transcribe_job or state.recording then
    require("s2t.ui.notify").warn("S2T is busy.")
    return
  end

  local origin = capture_origin()
  local target = nil
  local source_text = nil

  local range = buffer.get_visual_range()
  if range then
    source_text = buffer.get_selection_text() or ""
    target = vim.tbl_extend("force", { type = "range" }, range)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "n", true)
    log.trace("Orchestrator", "polish source=visual", { len = #source_text })
  elseif state.last_text and state.last_text ~= "" then
    source_text = state.last_text
    target = { type = "cursor" }
    log.trace("Orchestrator", "polish source=last_transcription", { len = #source_text })
  else
    source_text = buffer.get_current_line()
    target = { type = "line", bufnr = vim.api.nvim_get_current_buf(), row = vim.api.nvim_win_get_cursor(0)[1] - 1 }
    log.trace("Orchestrator", "polish source=line", { len = #source_text })
  end

  if not source_text or source_text == "" then
    clear_origin(origin)
    require("s2t.ui.notify").warn("No text to polish")
    return
  end

  M._polish_vibe(source_text, target, { origin = origin })
end

function M.polish_from_history(_item)
  if state.deepseek_job or state.transcribe_job or state.recording then
    require("s2t.ui.notify").warn("S2T is busy.")
    return
  end
  local origin = capture_origin()
  log.trace("Orchestrator", "polish source=history", { history_id = _item.id, len = _item.text and #_item.text or 0 })
  local text = _item.text or ""
  if text == "" then
    clear_origin(origin)
    require("s2t.ui.notify").warn("No text in history item")
    return
  end
  M._polish_vibe(text, { type = "cursor" }, { source_history_id = _item.id, origin = origin })
end

function M._polish_vibe(text, target, meta)
  meta = meta or {}
  local task = "vibe coding"

  local provider = require("s2t.ai.provider")
  local selected_provider = provider.select_provider_interactive()
  if not selected_provider then
    clear_origin(meta.origin)
    require("s2t.ui.notify").info("Canceled")
    return
  end

  provider.set_default_provider(selected_provider)

  local provider_names = {
    deepseek = "DeepSeek",
  }
  local provider_name = provider_names[selected_provider] or selected_provider

  log.info("Orchestrator", "ai processing start", {
    provider = selected_provider,
    provider_name = provider_name,
    task = task,
    len = #text,
    source_history_id = meta.source_history_id,
  })

  local ok, status = pcall(require, "s2t.ui.nui.status")
  if ok then
    state.deepseek_ui = status.open({ title = provider_name, status = "Processing…" })
  else
    require("s2t.ui.notify").info(string.format("%s processing…", provider_name))
  end

  state.deepseek_cancelled = false
  state.deepseek_origin = meta.origin

  state.deepseek_job = provider.process_text(text, selected_provider, {
    task = task,
    on_success = function(result)
      state.deepseek_job = nil
      close_deepseek_ui()

      log.info("Orchestrator", "ai processing success", {
        provider = selected_provider,
        task = task,
        input_len = result.original_text and #result.original_text or nil,
        output_len = result.output_text and #result.output_text or nil,
        model = result.model,
      })

      local function finalize_accept(final_text)
        apply_target(target, final_text, meta.origin)
        clear_origin(meta.origin)
        state.deepseek_origin = nil

        local item = history.add({
          text = final_text,
          provider = selected_provider,
          task_type = task,
          source_history_id = meta.source_history_id,
          metadata = {
            model = result.model,
            usage = result.usage,
          },
        })
        state.last_text = final_text
        state.last_history_id = item and item.id or nil

        log.info("Orchestrator", "ai processing applied", {
          provider = selected_provider,
          task = task,
          history_id = state.last_history_id,
          output_len = #final_text,
        })
        require("s2t.ui.notify").info("S2T pasted")
      end

      local function finalize_cancel()
        clear_origin(meta.origin)
        state.deepseek_origin = nil
        require("s2t.ui.notify").info("Canceled")
      end

      local ok2, compare = pcall(require, "s2t.ui.nui.compare")
      if ok2 then
        compare.open({
          original_title = " Original ",
          result_title = string.format(" Result - %s (Enter accept, y copy, q cancel) ", provider_name),
          original = result.original_text,
          result = result.output_text,
          on_accept = finalize_accept,
          on_cancel = finalize_cancel,
        })
        return
      end

      local ok_confirm, confirm = pcall(require, "s2t.ui.nui.confirm")
      if ok_confirm then
        confirm.open({
          title = string.format(" %s (Enter paste, y copy, q cancel) ", provider_name),
          text = result.output_text,
          on_accept = finalize_accept,
          on_cancel = finalize_cancel,
        })
        return
      end

      vim.ui.select({ "Paste", "Copy", "Cancel" }, { prompt = string.format("%s result> ", provider_name) }, function(choice2)
        if choice2 == "Paste" then
          finalize_accept(result.output_text)
          return
        end

        if choice2 == "Copy" then
          buffer.yank_to_register("+", result.output_text)
          clear_origin(meta.origin)
          state.deepseek_origin = nil
          require("s2t.ui.notify").info("Copied to clipboard")
          return
        end

        finalize_cancel()
      end)
    end,
    on_error = function(err)
      state.deepseek_job = nil
      close_deepseek_ui()
      if state.deepseek_cancelled then
        state.deepseek_cancelled = false
        clear_origin(meta.origin)
        state.deepseek_origin = nil
        return
      end
      clear_origin(meta.origin)
      state.deepseek_origin = nil
      log.error("Orchestrator", "ai processing error", { provider = selected_provider, error = tostring(err) })
      require("s2t.ui.notify").error(tostring(err))
    end,
  })
end

function M.cancel()
  log.debug("Orchestrator", "cancel requested", {
    has_recording = state.recording ~= nil,
    has_transcribe_job = state.transcribe_job ~= nil,
    has_deepseek_job = state.deepseek_job ~= nil,
  })

  if state.recording then
    M.cancel_recording()
    return
  end

  if state.transcribe_job then
    state.transcribe_cancelled = true
    state.transcribe_job.cancel("sigterm")
    state.transcribe_job = nil
    close_transcribe_ui()
    clear_origin(state.transcribe_origin)
    state.transcribe_origin = nil
    require("s2t.ui.notify").warn("S2T canceled")
    return
  end

  if state.deepseek_job then
    state.deepseek_cancelled = true
    state.deepseek_job.cancel("sigterm")
    state.deepseek_job = nil
    close_deepseek_ui()
    clear_origin(state.deepseek_origin)
    state.deepseek_origin = nil
    require("s2t.ui.notify").warn("S2T canceled")
    return
  end

  require("s2t.ui.notify").info("Nothing to cancel")
end

return M
