--!strict
local outer = require("./config")
local child = require("@self/nested")
return outer.factor * child
