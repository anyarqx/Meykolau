--!strict
counter:increment()
counter:increment(4)

local total: number = add(counter.value)
assert(total >= 0)
local d: Device = sensor()
local device: Device = Device.new(3)
local scaled: string = counter:scale("value=")
local n: number = counter:scale(2)
assert(d:inspect() == 8 and device.serial == 3 and #scaled + n >= 0)
local sample: number = createDevice("Sensor"):sample()
assert(sample > 0)
local rest: Mode = inverse(Mode.active)
counter:increment(nil)
assert(rest == "standby")
local sum: Reading = reading(1) + reading(2)
assert(sum.amount == 3)
assert(calibration[1][2] == 2)

local function describe(value: unknown): string
	if typeof(value) == "Device" then
		return `device {value.serial}`
	elseif typeof(value) == "Reading" then
		return `reading of {value.amount}`
	end
	return typeof(value)
end
assert(describe(device) == "device 3" and describe(sum) == "reading of 3" and describe(3) == "number")

local batch = calibrated({ unit = "V", readings = { 2, 3 } })
local accepted, failure = pcall(Device.new, 0 / 0)
assert(not accepted and typeof(failure) == "HostError" and failure.code == "argument")
assert(batch.readings[2] == 6 and table.isfrozen(batch) and table.isfrozen(batch.readings))

local found = probe(3)
if found.kind == "hit" then
	local distance: number = found.distance
	assert(distance == 3)
else
	local reason: string = found.reason
	error(reason)
end
local known: Hit = { kind = "hit", distance = 1 }
assert(known.distance == 1)
