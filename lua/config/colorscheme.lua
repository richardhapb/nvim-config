local utils = require "functions.utils"
local M = {}

local function custom_hl()
  vim.api.nvim_create_autocmd("VimEnter", {
    group = vim.api.nvim_create_augroup("ColorschemeWinSeparator", { clear = true }),
    callback = function()
      vim.api.nvim_set_hl(0, 'WinSeparator', { fg = "#AAAAAA" })
    end
  })

  vim.api.nvim_create_autocmd('ColorScheme', {
    group = vim.api.nvim_create_augroup("Colorscheme", { clear = true }),
    callback = function(args)
      local cs = args.match
      local rose_pine = utils.safe_pattern("rose-pine")
      local hl = vim.api.nvim_set_hl

      -- Transparency
      hl(0, 'Normal', { bg = "NONE", ctermbg = "None" })
      hl(0, 'FzfLuaNormal', { bg = "NONE", ctermbg = "None" })
      hl(0, 'NormalNC', { bg = "NONE", ctermbg = "None" })
      hl(0, 'NormalFloat', { bg = "NONE", ctermbg = "None" })
      hl(0, 'FloatBorder', { bg = 'NONE' })
      hl(0, 'SignColumn', { bg = "NONE" })
      hl(0, 'VertSplit', { bg = "NONE" })
      hl(0, 'FoldColumn', { bg = "NONE" })
      hl(0, 'Folded', { bg = "NONE" })

      -- LSP autocompletion
      vim.o.pumborder = 'rounded'
      hl(0, 'Pmenu', { bg = 'NONE' })
      hl(0, 'PmenuBorder', { bg = 'NONE', fg = "#996666" })

      -- TERM
      hl(0, "ModesCopy", { ctermfg = 0, fg = "#000000", bg = "#f6c177" })
      hl(0, "TermNormal", { ctermfg = 0, fg = "#000000", bg = "#f6c177" })
      hl(0, "ModesDelete", { ctermfg = 0, fg = "#222222", bg = "#eb6f92" })
      hl(0, "ModesFormat", { ctermfg = 0, fg = "#222222", bg = "#ebbcba" })
      hl(0, "ModesInsert", { ctermfg = 0, fg = "#222222", bg = "#9ccfd8" })
      hl(0, "ModesReplace", { ctermfg = 0, fg = "#222222", bg = "#31748f" })
      hl(0, "ModesVisual", { ctermfg = 0, fg = "#222222", bg = "#c4a7e7" })

      -- Theme customization
      hl(0, 'CursorLine', { bg = "#333333" })
      hl(0, 'lCursor', { fg = "#000000" })
      hl(0, 'LineNr', { fg = "#FFFFFF" })
      hl(0, 'LineNrAbove', { fg = "#CCCCCC" })
      hl(0, 'LineNrBelow', { fg = "#CCCCCC" })
      hl(0, 'EndOfBuffer', { fg = "#999999" })
      hl(0, 'StatusLine', { bg = "#333333", fg = "#CCCCCC" })
      hl(0, 'StatusLineNC', { bg = "#333333", fg = "#BBBBBB" })
      hl(0, 'DiagnosticUnnecessary', { fg = "#cccccc" })
      hl(0, 'LspReferenceTarget', { bg = "#111111" })
      hl(0, 'LspReferenceText', { bg = "#111111" })

      local comment = "#99aa99"

      -- Rose pine
      local visual = { bg = "#5194af" }
      if cs:find(rose_pine) then
        visual = { bg = "#ab4f52" }
        -- Tokens
        comment = "#9999cc"
        -- Soften the default text: rose-pine's Normal fg (#e0def4) reads too
        -- bright/heavy. Dim it to a softer gray, closer to plain-vim's tone.
        hl(0, 'Normal', { fg = "#bbbac7", bg = "NONE", ctermbg = "None" })
        hl(0, 'NormalNC', { fg = "#bbbac7", bg = "NONE", ctermbg = "None" })
        hl(0, '@markup.raw.markdown_inline', { fg = "#9999FF", bg = nil })
        hl(0, 'String', { fg = "#ddaa00", bg = nil })
        hl(0, '@lsp.type.typeParameter.python', { fg = "#eb6f92", bg = nil })

        -- Diffs
        hl(0, "DiffText", { bg = "#111111" })
        hl(0, "DiffTextAdd", { bg = "#111111" })
      end

      -- Visual
      hl(0, 'Visual', visual)
      hl(0, 'VisualNOS', visual)

      hl(0, 'Comment', { fg = comment })

      hl(0, "NonText", { fg = "#999999" })
      hl(0, "SpecialKey", { fg = "#444444" })
      hl(0, "Whitespace", { fg = "#282828" })

      -- Diff
      hl(0, 'DiffAdd', { bg = "#004000" })
      hl(0, 'DiffChange', { bg = "#000040" })
      hl(0, 'DiffDelete', { bg = "#400000" })
      -- enhanced_diff_hl links diffview's deleted lines to Comment; define the
      -- group first so its default link doesn't win.
      hl(0, 'DiffviewDiffDeleteDim', { link = 'DiffDelete' })

      -- Mode
      hl(0, 'ModeMsg', { bg = "NONE", fg = "#FFCC00" })

      -- Diagnostics
      hl(0, 'DiagnosticError', { fg = "#CC0000", bg = nil })
      hl(0, 'DiagnosticWarn', { fg = "#FFFF00", bg = nil })
      hl(0, 'DiagnosticHint', { fg = "#00FFFF", bg = nil })
      hl(0, 'DiagnosticInfo', { fg = "#AAAAAA", bg = nil })
      hl(0, 'DiagnosticVirtualTextError', { fg = "#CC0000", bg = nil })
      hl(0, 'DiagnosticVirtualTextWarn', { fg = "#FFFF00", bg = nil })
      hl(0, 'DiagnosticVirtualTextHint', { fg = "#00FFFF", bg = nil })
      hl(0, 'DiagnosticVirtualTextInfo', { fg = "#AAAAAA", bg = nil })
    end
  })
end

function M.enable_custom(cs)
  custom_hl()
  vim.o.background = "dark"
  vim.cmd("colorscheme " .. cs)
end

return M
