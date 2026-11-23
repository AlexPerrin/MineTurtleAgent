-- Run from the repo root:  lua5.2 tests/run_tests.lua [name-filter]
package.path = "./?.lua;" .. package.path

local filter = arg and arg[1]
local T = require("tests.lib")

local suites = {
  "tests.test_store",
  "tests.test_nav",
  "tests.test_mine",
  "tests.test_recovery",
  "tests.test_sim",
  "tests.test_net",
  "tests.test_gps",
  "tests.test_m2_scenario",
  "tests.test_m2_fuzz",
  "tests.test_m2_update",
  "tests.test_m3a",
  "tests.test_m3b",
  "tests.test_m3c",
  "tests.test_m3d",
  "tests.test_m3e",
  "tests.test_m4",
  "tests.test_m5",
  "tests.test_m6",
}
for _, name in ipairs(suites) do
  if not filter or name:find(filter, 1, true) then
    local ok, err = pcall(require, name)
    if not ok then
      if tostring(err):find("module '" .. name .. "' not found", 1, true) then
        print("(skipped " .. name .. ": not written yet)")
      else
        T.failed = T.failed + 1
        print("ERROR loading " .. name .. ": " .. tostring(err))
      end
    end
  end
end
os.exit(T.report() and 0 or 1)
