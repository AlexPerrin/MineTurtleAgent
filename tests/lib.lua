-- Tiny test harness: plain Lua 5.2, no dependencies.
local T = { passed = 0, failed = 0, failures = {} }

function T.eq(a, b, msg)
  if a ~= b then
    error((msg or "values differ") .. ": expected " .. tostring(b) .. ", got " .. tostring(a), 2)
  end
end

function T.truthy(v, msg)
  if not v then error(msg or "expected truthy value", 2) end
end

function T.test(name, fn)
  -- ONLY=<text>: run just the tests whose name contains it (long sweeps by hand)
  local only = os.getenv("ONLY")
  if only and not name:find(only, 1, true) then return end
  local ok, err = xpcall(fn, function(e)
    if type(e) == "table" then return "error object: " .. tostring(e) end
    return tostring(e) .. "\n" .. debug.traceback("", 2)
  end)
  if ok then
    T.passed = T.passed + 1
    print("  ok   " .. name)
  else
    T.failed = T.failed + 1
    T.failures[#T.failures + 1] = name
    print("  FAIL " .. name .. "\n" .. tostring(err))
  end
end

function T.report()
  print(string.format("\n%d passed, %d failed", T.passed, T.failed))
  return T.failed == 0
end

return T
