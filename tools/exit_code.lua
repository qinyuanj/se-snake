local M = {
  OK = 0,
  FAILURE = 1,
  USAGE = 2,
  UNAVAILABLE = 3,
}

function M.unavailable(msg)
  error({ code = M.UNAVAILABLE, msg = msg }, 0)
end

function M.protect(fn, ...)
  local ok, result = pcall(fn, ...)
  if not ok then
    if type(result) == "table" and result.code == M.UNAVAILABLE then
      io.stderr:write(tostring(result.msg) .. "\n")
      return M.UNAVAILABLE
    end
    io.stderr:write(tostring(result) .. "\n")
    return M.FAILURE
  end
  if type(result) == "number" then return result end
  return M.OK
end

return M
