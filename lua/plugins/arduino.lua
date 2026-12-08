return {
  "yuukiflow/Arduino-Nvim",
  ft = "arduino",
  opts = {
    use_default_keymaps = false,
    keymaps = {
      { mode = "n", key = "<Leader>mc", func = ":InoCheck<CR>" },
      { mode = "n", key = "<Leader>mu", func = ":InoUpload<CR>" },
      { mode = "n", key = "<Leader>ms", func = ":InoStatus<CR>" },
      { mode = "n", key = "<Leader>mg", func = ":InoGUI<CR>" },
      { mode = "n", key = "<Leader>mm", func = ":InoMonitor<CR>" },
      { mode = "n", key = "<Leader>ml", func = ":InoLib<CR>" },
      { mode = "n", key = "<Leader>mb", func = ":InoSelectBoard<CR>" },
      { mode = "n", key = "<Leader>mp", func = ":InoSelectPort<CR>" },
      { mode = "n", key = "<Leader>mr", func = ":InoUploadReset<CR>" },
    },
  },
  dependencies = {
    "nvim-telescope/telescope.nvim",
    -- optional: remove if you use Neovim's built-in LSP (>= 0.11)
    "neovim/nvim-lspconfig",
  },
  config = function(_, opts)
    -- Upstream `commands.upload_reset` calls `utils.append_to_buffer(...)`, which
    -- does not exist, with undefined `buf`/`win`/`opts` globals, so `:InoUploadReset`
    -- raises "attempt to call field 'append_to_buffer' (a nil value)". It also uses
    -- the BSD `stty -f` flag, which is `-F` on Linux. Override it until fixed upstream.
    -- The override must happen before `setup()`, which registers the user command with
    -- the function value it sees at that moment.
    local commands = require("Arduino-Nvim.commands")
    local gui = require("Arduino-Nvim.gui")
    local uv = vim.uv or vim.loop

    -- Every output window (`:InoCheck`, `:InoUpload`, `:InoUploadReset`, `:InoStatus`,
    -- `:InoList`, ...) goes through `gui.show_in_floating_window`. Close it once the
    -- command has finished and printed nothing for DISMISS_MS. <CR> still closes it
    -- immediately.
    local DISMISS_MS = 5000
    local show_in_floating_window = gui.show_in_floating_window
    local dismiss_timer = assert(uv.new_timer())
    local output_win

    -- A job keeps the window open through one silent stretch only: once more output
    -- follows, it is ignored. `avrdude` spins forever when its port disappears
    -- mid-upload, and such a leftover would otherwise pin every later window.
    local holding, stale = {}, {}

    -- `jobstart("arduino-cli ...")` runs through the shell, so the command line is the
    -- last argv entry. The serial monitor is long-lived and has its own window.
    local function running_jobs()
      local jobs = {}
      for _, chan in ipairs(vim.api.nvim_list_chans()) do
        local cmd = chan.stream == "job" and chan.argv and chan.argv[#chan.argv] or ""
        if
          not stale[chan.id]
          and cmd:match("^arduino%-cli ")
          and not cmd:match("^arduino%-cli monitor ")
        then
          jobs[#jobs + 1] = chan.id
        end
      end
      return jobs
    end

    local dismiss
    dismiss = vim.schedule_wrap(function()
      local open = output_win and vim.api.nvim_win_is_valid(output_win)
      holding = running_jobs()
      if open and #holding > 0 then
        dismiss_timer:start(DISMISS_MS, 0, dismiss)
        return
      end
      if open then
        vim.api.nvim_win_close(output_win, true)
      end
      output_win = nil
    end)

    -- The plugin appends to a fresh scratch buffer, whose first line is empty, so the
    -- output starts with a blank line. Drop it and shrink the window by that line.
    local function drop_leading_blank()
      if not (output_win and vim.api.nvim_win_is_valid(output_win)) then
        return
      end
      local buf = vim.api.nvim_win_get_buf(output_win)
      local count = vim.api.nvim_buf_line_count(buf)
      if count < 2 or vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] ~= "" then
        return
      end
      vim.api.nvim_buf_set_lines(buf, 0, 1, false, {})
      local win_opts = vim.api.nvim_win_get_config(output_win)
      win_opts.height = math.min(count - 1, vim.o.lines - 2)
      win_opts.row = vim.o.lines - win_opts.height - 2
      vim.api.nvim_win_set_config(output_win, win_opts)
    end

    gui.show_in_floating_window = function(data, win_opts)
      for _, id in ipairs(holding) do
        stale[id] = true
      end
      holding = {}

      local had_window = output_win and vim.api.nvim_win_is_valid(output_win)
      show_in_floating_window(data, win_opts)
      if not had_window then
        -- The plugin enters the window it has just created.
        output_win = vim.api.nvim_get_current_win()
      end
      drop_leading_blank()
      dismiss_timer:start(DISMISS_MS, 0, dismiss)
    end

    commands.upload_reset = function()
      local port = _ArduinoConfigValues.port
      local sketch_dir = vim.fn.shellescape(vim.fn.expand("%:p:h"))
      local stty_flag = uv.os_uname().sysname == "Linux" and "-F" or "-f"

      gui.show_in_floating_window({
        "--- Attempting upload with manual reset ---",
        "Resetting board on " .. port .. " at 1200 baud...",
      })

      os.execute(string.format("stty %s %s 1200", stty_flag, vim.fn.shellescape(port)))

      vim.defer_fn(function()
        local upload_cmd = string.format(
          "arduino-cli upload -p %s --fqbn %s --verify %s",
          port,
          _ArduinoConfigValues.board,
          sketch_dir
        )
        gui.show_in_floating_window({ "Starting upload after reset..." })

        vim.fn.jobstart(upload_cmd, {
          stdout_buffered = false,
          on_stdout = function(_, data)
            if data then
              gui.show_in_floating_window(data)
            end
          end,
          on_stderr = function(_, data)
            if data and #data > 0 and data[1]:match("%S") then
              gui.show_in_floating_window(vim.tbl_map(function(line)
                return "Error: " .. line
              end, data))
            end
          end,
          on_exit = function(_, exit_code)
            if exit_code == 0 then
              gui.show_in_floating_window({ "--- Upload with reset Complete ---" })
            else
              gui.show_in_floating_window({ "--- Upload with reset Failed ---" })
            end
          end,
        })
      end, 2000)
    end

    -- `arduino-cli` reads the sketch from disk, so write the modified buffers of the
    -- sketch directory before compiling or uploading. Buffers of other directories are
    -- left alone. `:InoCheck` calls `commands.compile` through the table, so wrapping
    -- the table entries covers it too.
    local function write_sketch_buffers(dir)
      local wrote = false
      for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        local name = vim.api.nvim_buf_get_name(buf)
        if
          vim.api.nvim_buf_is_loaded(buf)
          and vim.bo[buf].modified
          and vim.bo[buf].buftype == ""
          and not vim.bo[buf].readonly
          and name ~= ""
          and vim.fs.dirname(name) == dir
        then
          local ok, err = pcall(vim.api.nvim_buf_call, buf, function()
            vim.cmd("silent write")
          end)
          if ok then
            wrote = true
          else
            gui.show_in_floating_window({ "Error: could not write " .. name .. ": " .. tostring(err) })
          end
        end
      end
      gui.show_in_floating_window({
        wrote and "--- Wrote sketch to disk ---" or "--- Sketch already saved ---",
      })
    end

    -- The commands take the sketch directory from `%`, so the output window's scratch
    -- buffer must not be the current one: that happens when a command runs while the
    -- previous window still has focus, and it would compile the working directory.
    local function sketch_window()
      local win = vim.api.nvim_get_current_win()
      local function usable(w)
        local buf = vim.api.nvim_win_get_buf(w)
        return vim.bo[buf].buftype == "" and vim.api.nvim_buf_get_name(buf) ~= ""
      end
      if usable(win) then
        return win
      end
      for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_win_get_config(w).relative == "" and usable(w) then
          return w
        end
      end
      return nil
    end

    -- arduino-cli requires the main sketch file to match its folder name, so a
    -- Studuino checkout cloned under another name (e.g. `Studuino/` holding
    -- `Arduino.ino`) does not compile from `%:p:h`. Such checkouts ship
    -- `arduino-cli.sh`, whose `--stage` prints a folder that does compile.
    local function staged_sketch_dir(dir)
      local script = dir .. "/arduino-cli.sh"
      if vim.fn.executable(script) ~= 1 then
        return dir
      end
      local out = vim.fn.system({ script, "--stage" })
      if vim.v.shell_error ~= 0 then
        return nil, vim.trim(out)
      end
      return vim.trim(out)
    end

    -- `upload` calls `compile` through the table, so only the outermost wrapper writes
    -- and reports; otherwise the message appears twice.
    local wrapping = false

    for _, name in ipairs({ "compile", "upload", "upload_slow", "upload_reset", "upload_debug" }) do
      local command = commands[name]
      commands[name] = function(...)
        if wrapping then
          return command(...)
        end
        local win = sketch_window()
        if not win then
          gui.show_in_floating_window({ "Error: no sketch window to compile from" })
          return
        end
        vim.api.nvim_set_current_win(win)
        local dir = vim.fn.expand("%:p:h")
        write_sketch_buffers(dir)
        if vim.api.nvim_win_is_valid(win) then
          vim.api.nvim_set_current_win(win)
        end
        local sketch_dir, err = staged_sketch_dir(dir)
        if not sketch_dir then
          gui.show_in_floating_window({ "Error: " .. err })
          return
        end
        -- The commands build their arduino-cli command lines from `expand("%:p:h")`
        -- before they return, so answer it with the sketch folder for that long.
        local expand = vim.fn.expand
        vim.fn.expand = function(expr, ...)
          if expr == "%:p:h" then
            return sketch_dir
          end
          return expand(expr, ...)
        end
        wrapping = true
        local ok, result = pcall(command, ...)
        wrapping = false
        vim.fn.expand = expand
        if not ok then
          error(result, 0)
        end
        return result
      end
    end

    require("Arduino-Nvim").setup(opts)
  end,
}