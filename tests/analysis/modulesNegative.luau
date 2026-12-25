--!strict
local devices = require("@native/devices")
local source: SignalSource<number> = require("@std/signal").new()
devices.missing()
source:emit("wrong")
source.event:connect(function(value: string)
	print(value)
end)
