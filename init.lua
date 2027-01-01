-- Importing Options
require("core.options")

-- Importing keymaps
require("core.keymaps")

-- Wallpaper-derived dynamic themes (generated colors/dynamic-{dark,light}.lua)
require("core.levix.dynamic").setup()

-- Importing Lazy The Package Manager
require("config.lazy")

-- Importing Commands
require("core.commands")

-- Importing the profile framework (opt-in feature sets; nothing loads when off)
require("core.levix.profiles").setup()
