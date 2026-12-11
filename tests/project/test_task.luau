--!strict
local seen = false
task.defer(function()
	seen = true
end)
task.wait()
task.wait()
assert(seen)
