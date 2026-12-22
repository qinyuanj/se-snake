local ok, err = require("server.gate.api").Host.mount()
if not ok then
  error("host mount failed: " .. tostring(err), 0)
end
return ok
