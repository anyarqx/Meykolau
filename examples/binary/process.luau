--!strict
local b: buffer = allocateBytes(4)
buffer.writeu8(b, 1, 255)
local singles = buffer.create(4)
buffer.copy(singles, 0, b)
for i = 1, 2 do
	assert(invert(singles, i, 1) == 1)
end
assert(invert(b, 1, 2) == 2)
assert(buffer.tostring(b) == buffer.tostring(singles))
assert(not pcall(invert, b, -1, 1) and not pcall(invert, b, 1, 4))
assert(not pcall(invert, b, 0, -1))
assert(invert(b, 4, 0) == 0)
return b
