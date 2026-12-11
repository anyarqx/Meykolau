--!strict
local config = require("./config")
assert(config.factor == 4)
assert(not pcall(require, "../other"))
task.wait(0)
assert(require("./package") == 12)
