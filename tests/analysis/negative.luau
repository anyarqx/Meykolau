--!strict
counter:increment("four")
counter.value = 2
counter:missing()
createDevice("Device"):sample()
createDevice("Other")
counter:scale(false)
inverse("other")
add(nil, 1)
calibration[1][2] = 4
add(true)
calibrated({ unit = "V", readings = { false } })
calibrated({ unit = "V", readings = { 1 } }).readings[1] = 9
print(probe(1).distance)
local met = probe(1)
if met.kind == "hit" then
	print(met.reason)
end
local _wrong: Hit = { kind = "miss", distance = 1 }
local _short: Hit = { kind = "hit" }
