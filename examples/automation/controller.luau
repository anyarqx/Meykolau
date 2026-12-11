--!strict
return function(readSensor: (number) -> number, waitTick: () -> (), target: number): number
	local stored = 0
	while stored < target do
		stored += readSensor(2)
		waitTick()
	end
	return stored
end
