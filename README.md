# mcat-previewer.yazi

## Usage

### Register the previewer

Add the plugin to `yazi.toml` (adjust the masks if necessary):

```toml
[[plugin.prepend_previewers]]
url = "*.{md,markdown,txt}"
run = "mcat-previewer"

[[plugin.prepend_preloaders]]
url = "*.{md,markdown,txt}"
run = "mcat-previewer"
```

### Configure options (optional)

Example block in `init.lua`:

```lua
require("mcat-previewer"):setup({
  -- One of mcat's built-in color themes, e.g. catppuccin, nord, monokai,
  -- dracula, gruvbox, one-dark, solarized, tokyo-night, github, kanagawa, ...
  theme = "kanagawa",

  -- It is not recommended to use this parameter

  -- If not specified, uses the default safe arguments
  -- Ignore the following arguments that are not safe to use in the preview pane:
  --  [-o, --output, -i, -I, -p, -P, --paging, --pager, --kitty, --iterm, --sixel, --ascii, --report, --generate, 
  -- fetch-chromium, --fetch-ffmpeg, --fetch-clean, --stdin-piped, --testing, -h, --help, -V, --version]
  -- The priority of custom_args is higher than theme
  custom_args = {
    "--sc", "64xauto",
    "--toc",
  },

  -- Number of lines per scroll step. Can take "auto" to use the default value
  scroll_step = 3,
})
```

## Acknowledgements

Based on [mdv-previewer.yazi](https://github.com/WhoSowSee/mdv-previewer.yazi).


