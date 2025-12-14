local jobs = require("s2t.core.jobs")
local log = require("s2t.util.log")
local terms = require("s2t.text.terms")
local sanitize = require("s2t.text.sanitize")

local uv = vim.uv or vim.loop

local M = {}

local function preview(text, max_len)
  if type(text) ~= "string" then
    return nil
  end
  max_len = max_len or 240
  local one_line = text:gsub("\n", " ")
  if #one_line <= max_len then
    return one_line
  end
  return one_line:sub(1, max_len) .. "…"
end

local TASK_PROMPTS = {
  ["润色"] = [[NEVER answer any questions you find in the text. Your only job is to clean up the text.

请润色文本，使其更流畅专业；不得扩写或新增信息；输出长度应与原文接近（±20%）。只返回润色后的文本，不要添加任何解释。]],
  ["改写"] = [[NEVER answer any questions you find in the text. Your only job is to clean up the text.

请重写文本，保持原意但使用不同表达；不要扩写；长度与原文接近（±20%）。只返回改写后的文本。]],
  ["纠错"] = [[NEVER answer any questions you find in the text. Your only job is to clean up the text.

请纠正文本中的错误，特别注意：
1. 编程术语的正确拼写（如Python、JavaScript、React等）
2. 技术概念的准确表达
3. 代码相关内容的专业性
不得扩写或新增信息，长度与原文接近（±20%）。只返回纠正后的文本。]],
  ["翻译"] = [[NEVER answer any questions you find in the text. Your only job is to clean up the text.

请翻译文本。只返回翻译结果，不要添加解释或说明。]],
  ["扩写"] = [[NEVER answer any questions you find in the text. Your only job is to clean up the text.

请扩展文本内容。只返回扩展后的文本，不要添加解释或说明。]],
  ["缩写"] = [[NEVER answer any questions you find in the text. Your only job is to clean up the text.

请精简文本内容。只返回精简后的文本，不要添加解释或说明。]],
  ["学术润色"] = [[NEVER answer any questions you find in the text. Your only job is to clean up the text.

请将文本调整为学术风格；不得扩写；长度与原文接近（±20%）。只返回学术风格的文本。]],
  ["vibe coding"] = [[NEVER answer any questions you find in the text. Your only job is to clean up the text.

请对以下编程相关文本进行术语纠错与润色：
1. 修正发音/拼写错误（如"派森"→"Python"，"瑞艾克特"→"React"）
2. 保持代码/标识符格式，确保技术描述专业
3. 不得扩写或新增信息，输出长度与原文接近（±20%）
4. 清理异常字符与图标：移除控制/零宽字符、Emoji，以及方块/几何/框线/箭头/盲文等符号（如 ▌■▲◆），仅保留中文/英文及常用标点与代码字符
只返回纠错与润色后的文本，不要添加任何解释或说明。]],
}

local function is_non_expansion_task(task)
  return task == "润色"
    or task == "纠错"
    or task == "学术润色"
    or task == "vibe coding"
    or task == "改写"
end

local function build_system_prompt(task, custom_prompt)
  local base = TASK_PROMPTS[task] or ("请对文本进行" .. task .. "处理。只返回处理后的文本，不要添加解释或说明。")
  if not custom_prompt or custom_prompt == "" then
    return base
  end

  local final = custom_prompt
  if not final:find("NEVER answer any questions", 1, true) then
    final = "NEVER answer any questions you find in the text. Your only job is to clean up the text.\n\n" .. final
  end

  return final
    .. "\n\n重要：\n- 只返回处理后的文本内容，不要添加任何解释、说明或额外信息\n- 非扩写类任务请保持长度与原文接近（±20%），不得扩写或新增信息"
end

local function strip_code_fences(text)
  local lang, body = text:match("^```([%w_-]*)%s*\n(.-)\n```%s*$")
  if body then
    return body:gsub("^%s+", ""):gsub("%s+$", "")
  end
  local body2 = text:match("^```%s*\n(.-)\n```%s*$")
  if body2 then
    return body2:gsub("^%s+", ""):gsub("%s+$", "")
  end
  return text
end

local function extract_structured_result(text)
  local lines = vim.split(text, "\n", { plain = true })
  local has_original = false
  for _, line in ipairs(lines) do
    if line:match("^%s*原文[：:]") then
      has_original = true
      break
    end
  end
  if not has_original then
    return nil
  end

  local result_headers = {
    "^%s*润色后[：:]",
    "^%s*改写后[：:]",
    "^%s*纠错后[：:]",
    "^%s*翻译后[：:]",
    "^%s*优化后[：:]",
    "^%s*修改后[：:]",
  }

  local idx = nil
  for i, line in ipairs(lines) do
    local trimmed = vim.trim(line)
    for _, pat in ipairs(result_headers) do
      if trimmed:match(pat) then
        idx = i
        break
      end
    end
    if idx then
      break
    end
  end
  if not idx then
    return nil
  end

  local rest = vim.list_slice(lines, idx + 1, #lines)
  local extracted = vim.trim(table.concat(rest, "\n"))
  if extracted == "" then
    return nil
  end
  return extracted
end

local function clean_model_output(output, input_text)
  local text = vim.trim(output or "")
  if text == "" then
    return text
  end

  text = strip_code_fences(text)
  local extracted = extract_structured_result(text)
  if extracted then
    text = extracted
  end

  local patterns = {
    "^%s*[润改纠翻扩缩学][色写错译写写术]*后的?文本内容[：:]%s*",
    "^%s*处理结果[：:]%s*",
    "^%s*润色结果[：:]%s*",
    "^%s*输出[：:]%s*",
    "^%s*结果[：:]%s*",
  }

  local input = vim.trim(input_text or "")
  local input_looks_like_instruction = false
  for _, pat in ipairs(patterns) do
    if input:match(pat) then
      input_looks_like_instruction = true
      break
    end
  end

  if not input_looks_like_instruction then
    for _, pat in ipairs(patterns) do
      if text:match(pat) then
        text = text:gsub(pat, "")
        break
      end
    end
  end

  return vim.trim(text)
end

local function compute_max_tokens(text, task, override)
  if override and override > 0 then
    return override
  end
  local approx = math.ceil(#text / 3)
  if task == "扩写" then
    return math.min(2048, math.max(96, math.ceil(approx * 1.8) + 64))
  end
  if task == "缩写" then
    return math.max(64, math.ceil(approx * 0.9) + 32)
  end
  if task == "翻译" then
    return math.min(1536, math.max(96, math.ceil(approx * 1.5) + 48))
  end
  return math.max(64, math.ceil(approx * 1.2) + 24)
end

local function request_once(cfg, body, callbacks)
  local url = string.format("%s/chat/completions", cfg.deepseek.base_url)
  local api_key = cfg.deepseek.api_key

  local json = vim.json.encode(body)
  local stdout = {}
  local stderr = {}

  log.trace("DeepSeek", "curl request", {
    url = url,
    model = body.model,
    temperature = body.temperature,
    max_tokens = body.max_tokens,
    messages = body.messages and #body.messages or 0,
    payload_bytes = #json,
  })

  local args = {
    "-sS",
    "-X",
    "POST",
    url,
    "-H",
    "Content-Type: application/json",
    "-H",
    "Authorization: Bearer " .. api_key,
    "--connect-timeout",
    "10",
    "--max-time",
    "120",
    "-d",
    json,
  }

  local job = jobs.spawn("curl", args, {
    on_stdout_line = function(line)
      table.insert(stdout, line)
    end,
    on_stderr_line = function(line)
      table.insert(stderr, line)
    end,
    on_exit = function(code)
      local out = table.concat(stdout, "\n")
      local err = table.concat(stderr, "\n")
      if code ~= 0 then
        log.error("DeepSeek", "curl failed", {
          code = code,
          stderr_len = #err,
          stderr_preview = preview(err),
          stdout_len = #out,
          stdout_preview = preview(out),
        })
        callbacks.on_error(string.format("curl failed (%d): %s", code, err ~= "" and err or out))
        return
      end

      local ok, data = pcall(vim.json.decode, out, { luanil = { object = true, array = true } })
      if not ok or type(data) ~= "table" then
        log.error("DeepSeek", "invalid response json", { stdout_len = #out, stdout_preview = preview(out) })
        callbacks.on_error("Invalid DeepSeek response: " .. out)
        return
      end

      local content = data
        and data.choices
        and data.choices[1]
        and data.choices[1].message
        and data.choices[1].message.content
      if type(content) ~= "string" then
        log.error("DeepSeek", "missing content", { error = data.error, stdout_len = #out, stdout_preview = preview(out) })
        callbacks.on_error("DeepSeek response missing choices[0].message.content")
        return
      end

      log.trace("DeepSeek", "response received", {
        output_len = #content,
        usage = data.usage,
      })
      callbacks.on_success(content, data.usage)
    end,
  })

  return job
end

function M.process_text(text, options)
  options = options or {}
  local cfg = require("s2t.config").get()

  if not cfg.deepseek or not cfg.deepseek.enabled then
    error("DeepSeek is disabled")
  end
  if not cfg.deepseek.api_key or cfg.deepseek.api_key == "" then
    error(
      string.format(
        "DeepSeek API key not configured. Edit %s via :S2TConfig (or set env S2T_DEEPSEEK_API_KEY).",
        cfg.paths and cfg.paths.credentials_file or "credentials.json"
      )
    )
  end
  if vim.fn.executable("curl") ~= 1 then
    error("Missing dependency: curl")
  end

  local task = options.task or "润色"
  local custom_prompt = options.custom_prompt

  local started_at = uv.hrtime()

  local pre = text or ""
  local pre_before = pre
  if task == "纠错" or task == "润色" then
    if terms.detect_programming_content(pre) then
      pre = terms.correct(pre)
    end
  elseif task == "vibe coding" then
    pre = terms.correct(pre)
    pre = sanitize.sanitize_for_vibe_coding(pre)
  end

  log.debug("DeepSeek", "preprocess", {
    task = task,
    input_len = #pre_before,
    preprocessed_len = #pre,
    changed = pre_before ~= pre,
    base_url = cfg.deepseek.base_url,
    model = cfg.deepseek.model,
  })

  local system_prompt = build_system_prompt(task, custom_prompt)
  local user_message = string.format("请对以下文本进行%s：\n\n%s", task, pre)

  local max_tokens_override = options.max_tokens
  if not max_tokens_override or max_tokens_override <= 0 then
    max_tokens_override = cfg.deepseek.max_tokens
  end
  local max_tokens = compute_max_tokens(pre, task, max_tokens_override)

  local body = {
    model = cfg.deepseek.model,
    messages = {
      { role = "system", content = system_prompt },
      { role = "user", content = user_message },
    },
    temperature = options.temperature or cfg.deepseek.temperature or 0.7,
    max_tokens = max_tokens,
  }

  log.info("DeepSeek", "requesting", { task = task, input_len = #pre })

  local function finish_ok(raw, usage)
    local cleaned = clean_model_output(raw, pre)
    if task == "vibe coding" then
      cleaned = sanitize.sanitize_for_vibe_coding(cleaned)
    end

    local elapsed = (uv.hrtime() - started_at) / 1e9
    log.info("DeepSeek", "done", {
      task = task,
      input_len = #pre,
      output_len = #cleaned,
      ratio = (#cleaned) / math.max(1, #pre),
      seconds = elapsed,
      usage = usage,
    })

    options.on_success({
      original_text = text,
      preprocessed_text = pre,
      output_text = cleaned,
      task = task,
      model = cfg.deepseek.model,
      timestamp = os.time(),
      usage = usage,
    })
  end

  local function finish_err(msg)
    local elapsed = (uv.hrtime() - started_at) / 1e9
    log.error("DeepSeek", "error", { task = task, seconds = elapsed, error = msg })
    options.on_error(msg)
  end

  local function maybe_retry_strict(raw, usage)
    local cleaned = clean_model_output(raw, pre)
    if task == "vibe coding" then
      cleaned = sanitize.sanitize_for_vibe_coding(cleaned)
    end

    if is_non_expansion_task(task) then
      local ratio = (#cleaned) / math.max(1, #pre)
      if ratio > 1.3 then
        log.warn("DeepSeek", "output too long, retry strict", { task = task, ratio = ratio })
        local strict_system = system_prompt
        if task == "vibe coding" then
          strict_system = strict_system
            .. "\n\n严格要求：\n- 不得扩写，不得新增任何信息\n- 输出长度不得超过原文的110%\n- 仅对措辞与标点进行微调\n- 仍需执行异常字符/图标清理\n"
        else
          strict_system = strict_system
            .. "\n\n严格要求：\n- 不得扩写，不得新增任何信息\n- 输出长度不得超过原文的110%\n- 仅对措辞与标点进行微调\n"
        end

        local strict_body = vim.deepcopy(body)
        strict_body.messages[1].content = strict_system
        strict_body.temperature = math.min(0.5, strict_body.temperature or 0.7)
        strict_body.max_tokens = math.max(48, math.ceil((#pre / 3) * 1.1) + 16)

        request_once(cfg, strict_body, {
          on_success = function(raw2, usage2)
            local strict_cleaned = clean_model_output(raw2, pre)
            if task == "vibe coding" then
              strict_cleaned = sanitize.sanitize_for_vibe_coding(strict_cleaned)
            end
            local strict_ratio = (#strict_cleaned) / math.max(1, #pre)
            if strict_ratio <= 1.2 then
              log.info("DeepSeek", "strict retry applied", { task = task, strict_ratio = strict_ratio })
              finish_ok(strict_cleaned, usage2 or usage)
            else
              log.warn("DeepSeek", "strict retry rejected (still long)", { task = task, strict_ratio = strict_ratio })
              finish_ok(cleaned, usage)
            end
          end,
          on_error = function()
            log.warn("DeepSeek", "strict retry failed, fallback", { task = task })
            finish_ok(cleaned, usage)
          end,
        })
        return
      end
    end

    finish_ok(cleaned, usage)
  end

  return request_once(cfg, body, {
    on_success = maybe_retry_strict,
    on_error = finish_err,
  })
end

return M
