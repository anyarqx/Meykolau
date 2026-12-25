--!strict
local control = require("./controller")
local devices = require("@native/devices")
local storage = devices.Storage.new(5)
assert(devices.output("sensor") == "sensor")
local source: SignalSource<number> = require("@std/signal").new()
local notices = 0
source.event:once(function(n: number)
	notices += n
end)

local discarded = task.delay(500, function()
	error("cancelled job ran")
end)
task.cancel(discarded)
local sampled = control(readSensor, function()
	source:emit(devices.units())
	task.wait()
end, storage.capacity)
assert(sampled == 6 and notices == 2)
source:close()
local finished: SignalSource<number> = require("@std/signal").new()
local observed = false
local subscription = finished.event:connect(function(amount)
	observed = amount == sampled
end)

task.defer(function()
	finished:emit(sampled)
end)
assert(finished.event:wait() == sampled)
assert(observed)
assert(not pcall(readSensor, -1))
subscription:disconnect()
finished:close()
local json = require("@std/json")
local report = json.decode(json.encode({ total = sampled, notes = json.null }))
assert(report.total == sampled and report.notes == json.null)
