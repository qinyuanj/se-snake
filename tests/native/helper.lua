package.path = table.concat({
  "./?.lua",
  "./?/init.lua",
  package.path,
}, ";")

return function()
  return true
end
