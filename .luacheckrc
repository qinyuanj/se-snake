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
    "Vector4",
    "World",
    "game",
  },
}

-- 试玩自测资产：仅 Studio 下加载的自测脚本需要访问引擎服务句柄。
-- 这是一处显式的窄授权，不适用于 client/ 下的生产代码。
files["client/test/ui/"] = {
  read_globals = {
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
