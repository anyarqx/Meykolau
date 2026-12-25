--!strict
local config = require("./config")
assert(config.factor == 4)
assert(not pcall(require, "../other"))
local exports = require("./exports")
local found: exports.Limit = 0
if local n = exports.below(2) then
	found = n
end
assert(found == 2 and (if local n = exports.below(5) then n else 0) == 0)
local turns = 0
while local n = exports.below(turns) do
	turns = n + 1
end
assert(turns == 3)
task.wait(0)
assert(require("./package") == 12)
