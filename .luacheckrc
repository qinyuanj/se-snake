std = "lua54"

include_files = {
  ".busted",
  "common/**/*.lua",
  "server/**/*.lua",
  "client/**/*.lua",
  "tools/**/*.lua",
  "tests/**/*.lua",
}

exclude_files = {
  "**/packages/**",
  "server/_trigger/**",
  "EggyAPI.lua",
  "EggyEditorAPI.lua",
  "data/**",
  "docs/**",
  "tmp/**",
  "target/**",
  ".toolcache/**",
  ".metrics/**",
  "types/**",
}

read_globals = {
  math = {
    fields = { "atan2" },
  },
}

ignore = {
  "212/self",
  "212/_.*",
  "213/_.*",
  "611",
  "612",
  "613",
  "614",
  "621",
  "631",
}

files["tests"] = {
  std = "+busted",
}

files["server/gate/host.lua"] = {
  read_globals = {
    "CFrame",
    "Color",
    "Color3",
    "Enums",
    "RaycastParams",
    "RemoteEvent",
    "Vector2",
    "Vector3",
    "game",
  },
}

files["client/gate/bootstrap.lua"] = {
  read_globals = {
    "CFrame",
    "Color",
    "Color3",
    "Enums",
    "RaycastParams",
    "RemoteEvent",
    "Vector2",
    "Vector3",
    "World",
    "game",
  },
}

files["tools/fast_runner.lua"] = {
  ignore = {
    "122",
    "212/self",
    "212/_.*",
    "213/_.*",
    "611",
    "612",
    "613",
    "614",
    "621",
    "631",
  },
}
