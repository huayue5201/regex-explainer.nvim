# regex-explainer.nvim

Lightweight regex explainer for Neovim. Parses regexes with Neovim's built-in
treesitter regex parser and renders a plain-English explanation in pure Lua —
no Python, no image protocols, no external dependencies.

## Features

- Manual popup by default (`gR` or commands); moving the cursor within the same regex keeps the popup open and highlights the matching narrative lines, railroad blocks, and the matching node in the source buffer (`highlight_source = true`), while moving outside the regex closes it and clears source highlights
- Auto popup uses a longer debounce (`debounce_ms`, default 200ms) so fast vertical cursor movement does not pop up the window
- Optional automatic popup via `auto = true`
- Covers named & numbered capture groups, non-capturing groups, alternation,
  character classes (including POSIX classes), quantifiers (greedy/lazy),
  lookaround assertions, backreferences, boundaries, inline flags, escapes
- Unknown nodes degrade gracefully instead of crashing
- Three renderers: narrative prose (`mode = "narrative"`), pure-text Unicode railroad diagram (`mode = "railroad"`), or both stacked with a divider (`mode = "both"`, default)
- Railroad style: `railroad_style = "full"` draws bypass/loop rails for quantifiers; `"compact"` keeps the same diagram structure but renders quantifiers inline (`a?`, `a*`, `a+`) to save height; `"auto"` uses full when it fits the available screen, otherwise falls back to compact
- Toggle with `gR`, or `:RegexExplainerShow` / `:RegexExplainerHide` / `:RegexExplainerToggle`
- Copy explanation with `gy`, or `:RegexExplainerYank [register]`
- Switch renderers at runtime with `:RegexExplainerNarrative` / `:RegexExplainerRailroad` / `:RegexExplainerBoth`

## Options (defaults)

```lua
require("regex_explainer").setup({
  mode = "both",                 -- "narrative" | "railroad" | "both"
  railroad_style = "full",       -- "full" (bypass/loop rails) | "compact" (inline quantifier labels) | "auto" (full if it fits, else compact)
  auto = false,
  display = "popup",             -- "popup" | "split"
  mapping = "gR",
  yank_mapping = "gy",
  yank_register = nil,           -- nil = auto ("+" with clipboard, else unnamed)
  debounce_ms = 200,             -- auto popup debounce (avoid opening while moving cursor quickly)
  highlight_debounce_ms = 30,    -- cursor-move highlight debounce inside an open popup
  highlight_source = true,       -- also highlight the matching node in the source buffer
  source_highlight_priority = 120, -- extmark priority for source highlight (below search/visual)
  anchor = "cursor",             -- "cursor" (relative to cursor, like original plugin) | "center" (centered on cursor)
  offset = { row = 1, col = 0 }, -- offset for anchor = "cursor"
  filetypes = {
    "javascript", "javascriptreact", "typescript", "typescriptreact",
    "ruby", "python", "go", "rust", "php", "java", "cs",
  },

  -- Popup appearance
  max_width = nil,               -- nil = fit terminal, or a number to cap width
  max_height = nil,              -- nil = fit terminal, or a number to cap height
  border = "none",               -- "none" | "single" | "rounded" | "double" | "shadow" | border table
  title = " Regex Explainer ",   -- shown only when border is not "none"
  title_pos = "center",          -- "left" | "center" | "right"
  wrap = true,
  winhighlight = "NormalFloat:NormalFloat",
  winblend = nil,                -- 0..100 transparent background, nil = default
  padding = { top = 1, right = 2, bottom = 1, left = 2 },
})
```

Highlight groups (defaults link to `Visual`, override with `nvim_set_hl`):
`RegexExplainerHighlight` for the popup and `RegexExplainerSourceHighlight` for the source buffer.

### Examples

```lua
-- No border (default)
border = "none"

-- Rounded border with title
border = "rounded"
title = " Regex Explainer "

-- Custom border table
border = { "┌", "─", "┐", "│", "┘", "─", "└", "│" }

-- Transparent/translucent background
winblend = 20

-- Show in a split instead of a float
display = "split"
```
