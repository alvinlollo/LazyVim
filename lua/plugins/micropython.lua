-- MicroPython on the ArtecRobo 2.0 core unit (Studuino:bit) with micropython.nvim.
-- Copied from ArtecPython/Resources/nvim/lua/plugins/micropython.lua by
-- `./setup.sh --with-editor`; see Resources/nvim/README.md there.

local SLOTS = { "0", "1", "2", "3", "4", "5", "6", "7", "8", "9" }

local function pick_slot()
  vim.ui.select(SLOTS, { prompt = "Program slot" }, function(slot)
    if slot then
      vim.cmd("MP transfer " .. slot)
    end
  end)
end

return {
  {
    "jim-at-jibba/micropython.nvim",
    dependencies = { "folke/snacks.nvim" },
    ft = "python",
    cmd = "MP",
    keys = {
      { "<Leader>mr", "<Cmd>MP run<CR>", ft = "python", desc = "MicroPython: run file on the board" },
      { "<Leader>mu", "<Cmd>MP transfer<CR>", ft = "python", desc = "MicroPython: save file to program slot" },
      { "<Leader>mt", pick_slot, ft = "python", desc = "MicroPython: save file to a chosen slot" },
      { "<Leader>mm", "<Cmd>MP repl<CR>", ft = "python", desc = "MicroPython: REPL" },
      {
        "<Leader>ms",
        function()
          require("micropython_nvim").repl_send_line()
        end,
        ft = "python",
        desc = "MicroPython: send line to the REPL",
      },
      {
        "<Leader>ms",
        function()
          require("micropython_nvim").repl_send_selection()
        end,
        mode = "x",
        ft = "python",
        desc = "MicroPython: send selection to the REPL",
      },
      { "<Leader>mx", "<Cmd>MP interrupt<CR>", ft = "python", desc = "MicroPython: interrupt (Ctrl-C)" },
      { "<Leader>mf", "<Cmd>MP files<CR>", ft = "python", desc = "MicroPython: board files" },
      { "<Leader>mi", "<Cmd>MP info<CR>", ft = "python", desc = "MicroPython: board info" },
      { "<Leader>mp", "<Cmd>MP set_port<CR>", ft = "python", desc = "MicroPython: choose port" },
      { "<Leader>ml", "<Cmd>MP install_lib<CR>", ft = "python", desc = "MicroPython: install pyatcrobo2 on the board" },
      { "<Leader>mR", "<Cmd>MP hard_reset<CR>", ft = "python", desc = "MicroPython: hard reset the board" },
    },
    opts = {},
    config = function(_, opts)
      local mp = require("micropython_nvim")
      local subcommands = require("micropython_nvim.commands").subcommands
      local config = require("micropython_nvim.config")
      local repl = require("micropython_nvim.repl")
      local terminal = require("micropython_nvim.terminal")
      local utils = require("micropython_nvim.utils")

      local function notify(msg, level)
        vim.notify(msg, level or vim.log.levels.INFO, { title = "ArtecPython" })
      end

      -- mpremote and artec.sh read files from disk, so write the current buffer first.
      local function write_current()
        if vim.bo.buftype == "" and vim.api.nvim_buf_get_name(0) ~= "" then
          vim.cmd("silent update")
        end
      end

      -- artec.sh of the checkout holding the current file, else of the working directory.
      local function artec_script()
        local name = vim.api.nvim_buf_get_name(0)
        local start = (vim.bo.buftype == "" and name ~= "") and vim.fs.dirname(name) or vim.fn.getcwd()
        local script = vim.fs.find("artec.sh", { upward = true, path = start, type = "file" })[1]
        if not script then
          notify("artec.sh not found above " .. start .. "; open Neovim in the ArtecPython checkout.", vim.log.levels.ERROR)
        end
        return script
      end

      -- The REPL holds the serial port while it is open.
      local function port_free()
        if repl.is_running() then
          notify("Close the REPL first (Ctrl-]): it holds the serial port.", vim.log.levels.ERROR)
          return false
        end
        return true
      end

      -- artec.sh argv with the plugin's port; artec.sh finds the board itself for "auto".
      local function artec_argv(script, args)
        local argv = { script }
        local port = config.get_port()
        if port ~= "" and port ~= "auto" then
          vim.list_extend(argv, { "--port", port })
        end
        return vim.list_extend(argv, args)
      end

      -- Run artec.sh in the background, reporting like the plugin's uploads.
      local function run_artec(args, what)
        local script = artec_script()
        if not script or not port_free() then
          return
        end
        notify(what .. " started")
        vim.system(artec_argv(script, args), { text = true }, vim.schedule_wrap(function(result)
          local output = vim.trim(result.stdout .. "\n" .. result.stderr)
          if result.code == 0 then
            notify(what .. " completed\n" .. output)
          else
            notify(what .. " failed (exit " .. result.code .. ")\n" .. output, vim.log.levels.ERROR)
          end
        end))
      end

      local function transfer(slot)
        local file = vim.api.nvim_buf_get_name(0)
        if vim.bo.buftype ~= "" or not vim.endswith(file, ".py") then
          notify("Open the .py file to transfer first.", vim.log.levels.ERROR)
          return
        end
        if slot and not slot:match("^%d$") then
          notify("Slot must be 0-9, not " .. slot, vim.log.levels.ERROR)
          return
        end
        write_current()
        local args = { "transfer", file }
        if slot then
          table.insert(args, slot)
        end
        local name = vim.fs.basename(file)
        run_artec(args, slot and ("Transfer of " .. name .. " to slot " .. slot) or ("Transfer of " .. name))
      end

      subcommands.transfer = {
        desc = "Save the current file to an Artec program slot and restart: transfer [0-9]",
        impl = function(args)
          transfer(args[1])
        end,
        complete = function(arglead, index)
          if index ~= 1 then
            return {}
          end
          return vim.tbl_filter(function(slot)
            return vim.startswith(slot, arglead)
          end, SLOTS)
        end,
      }
      subcommands.install_lib = {
        desc = "Copy the Robot Expansion Unit library (pyatcrobo2) to the board's /lib",
        impl = function()
          run_artec({ "install-lib" }, "pyatcrobo2 install")
        end,
      }
      -- Upstream :MP flash runs mpflash with stock MicroPython images; this board needs
      -- Artec's image written to its app partition only.
      subcommands.flash = {
        desc = "Update the Studuino:bit firmware with Artec's MicroPython image",
        impl = function()
          local script = artec_script()
          if script and port_free() then
            terminal.open(utils.shell_join(artec_argv(script, { "flash" })) .. "; " .. utils.PRESS_ENTER_PROMPT)
          end
        end,
      }
      -- :MP init would overwrite the files setup.sh manages; MicroPython 1.10 has no mip.
      subcommands.init = {
        desc = "Disabled in ArtecPython",
        hidden = true,
        impl = function()
          notify(":MP init is disabled here: setup.sh manages pyproject.toml, pyrightconfig.json and .micropython.", vim.log.levels.WARN)
        end,
      }
      subcommands.mip = {
        desc = "Disabled in ArtecPython",
        hidden = true,
        impl = function()
          notify("mip needs MicroPython 1.20+, and the Studuino:bit runs 1.10. Use :MP upload or :MP install_lib.", vim.log.levels.WARN)
        end,
      }

      local run, upload_current, upload_all = mp.run, mp.upload_current, mp.upload_all
      mp.run = function()
        write_current()
        run()
      end
      mp.upload_current = function()
        write_current()
        upload_current()
      end
      -- The scripts and Resources/ stay on the computer.
      mp.upload_all = function(o)
        o = o or {}
        o.args = vim.trim("Resources setup.sh artec.sh AGENTS.md " .. (o.args or ""))
        upload_all(o)
      end

      mp.setup(opts)
    end,
  },
  {
    "neovim/nvim-lspconfig",
    opts = {
      servers = {
        -- pyright from the Arch package (./setup.sh --with-editor), not Mason.
        -- pyright starts a new progress report on every analysis pass (two per edit), and
        -- noice stacks each one at the bottom right; without the capability it sends none.
        pyright = {
          mason = false,
          capabilities = { window = { workDoneProgress = false } },
        },
      },
    },
  },
}
