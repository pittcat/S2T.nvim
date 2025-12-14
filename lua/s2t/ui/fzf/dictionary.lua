local fzf = require("fzf-lua")

local dict = require("s2t.store.dictionary")
local log = require("s2t.util.log")
local notify = require("s2t.ui.notify")

local M = {}

local function parse_wrong(line)
  if not line then
    return nil
  end
  return line:match("^(.-)\t")
end

local function get_item(line)
  local wrong = parse_wrong(line)
  if not wrong then
    return nil
  end
  local mappings = dict.get_mappings()
  local correct = mappings[wrong]
  if not correct then
    return nil
  end
  return { wrong = wrong, correct = correct }
end

local function format_line(item)
  return string.format("%s\t%s => %s", item.wrong, item.wrong, item.correct)
end

local function prompt_pair(default_wrong, default_correct, on_done)
  vim.ui.input({ prompt = "Wrong term: ", default = default_wrong or "" }, function(wrong)
    if not wrong or wrong == "" then
      return
    end
    vim.ui.input({ prompt = "Correct term: ", default = default_correct or "" }, function(correct)
      if not correct or correct == "" then
        return
      end
      on_done(wrong, correct)
    end)
  end)
end

function M.show()
  local items = dict.list()
  log.debug("DictionaryUI", "open", { count = #items })
  local lines = {}
  for _, item in ipairs(items) do
    table.insert(lines, format_line(item))
  end

  fzf.fzf_exec(lines, {
    prompt = "S2T Dictionary> ",
    fzf_opts = {
      ["--with-nth"] = "2..",
      ["--delimiter"] = "\t",
      ["--no-multi"] = true,
    },
    preview = function(selected)
      local item = get_item(selected[1])
      if not item then
        return "No mapping"
      end
      return string.format("%s => %s", item.wrong, item.correct)
    end,
    actions = {
      ["default"] = function(selected)
        local item = get_item(selected[1])
        if not item then
          return
        end
        log.trace("DictionaryUI", "show", { wrong = item.wrong })
        notify.info(string.format("%s => %s", item.wrong, item.correct))
      end,
      ["ctrl-a"] = function()
        log.info("DictionaryUI", "add mapping")
        prompt_pair(nil, nil, function(wrong, correct)
          dict.upsert(wrong, correct)
          log.info("DictionaryUI", "saved", { wrong = wrong })
          notify.info("Mapping saved")
          vim.schedule(function()
            M.show()
          end)
        end)
      end,
      ["ctrl-e"] = function(selected)
        local item = get_item(selected[1])
        if not item then
          return
        end
        log.info("DictionaryUI", "edit mapping", { wrong = item.wrong })
        prompt_pair(item.wrong, item.correct, function(wrong, correct)
          if wrong ~= item.wrong then
            dict.delete(item.wrong)
          end
          dict.upsert(wrong, correct)
          log.info("DictionaryUI", "updated", { wrong = wrong })
          notify.info("Mapping updated")
          vim.schedule(function()
            M.show()
          end)
        end)
      end,
      ["ctrl-d"] = function(selected)
        local item = get_item(selected[1])
        if not item then
          return
        end
        log.warn("DictionaryUI", "delete mapping", { wrong = item.wrong })
        vim.ui.select({ "No", "Yes" }, { prompt = "Delete this mapping? " }, function(choice)
          if choice ~= "Yes" then
            return
          end
          dict.delete(item.wrong)
          log.info("DictionaryUI", "deleted", { wrong = item.wrong })
          notify.info("Mapping deleted")
          vim.schedule(function()
            M.show()
          end)
        end)
      end,
    },
  })
end

return M
