local ok, err = require("client.gate.api").Bootstrap.init({ auto_mount = true })
if not ok then
  error("client bootstrap failed: " .. tostring(err), 0)
end
return ok
