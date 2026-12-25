--!strict
local json = require("@std/json")

local function refused(text: string, fn: (any) -> any, value: any)
	local ok, reason = pcall(fn, value)
	local failure = reason :: any
	assert(not ok and typeof(failure) == "HostError" and failure.code == "json", tostring(reason))
	assert(string.find(failure.message, text, 1, true), failure.message)
end

-- What a text means, shown by how it is written again.
local readings: { [string]: string } = {
	["null"] = "null",
	[" true\r\n\t"] = "true",
	["[]"] = "[]",
	["{}"] = "{}",
	["[ {} , [ ] ]"] = "[{},[]]",
	["-0"] = "-0",
	["1E2"] = "100",
	["1e-400"] = "0",
	["5e-324"] = "5e-324",
	["1.7976931348623157e308"] = "1.7976931348623157e+308",
	["9007199254740993"] = "9007199254740992",
	['{"a":1,"a":[null]}'] = '{"a":[null]}',
	['{"1":2}'] = '{"1":2}',
	['"\\u00e9\\ud83d\\ude00\\/\\u001f"'] = '"é\u{1F600}/\\u001f"',
	['"\127"'] = '"\127"',
}
for text, again in readings do
	assert(json.encode(json.decode(text)) == again, text)
end

assert(json.decode('"\\b\\f\\n\\r\\t\\"\\\\\\u0000"') == '\b\f\n\r\t"\\\0')
assert(json.encode('\b\f\n\r\t"\\\0') == '"\\b\\f\\n\\r\\t\\"\\\\\\u0000"')
for _, number in { 1 / 3, 2 ^ 53, 1e21, 123456.789, -2.5e-8, 0.1 } do
	assert(json.decode(json.encode(number)) == number)
end

-- Null, and tables without contents.
local null = json.decode("[null]")[1]
assert(null == json.null and tostring(null) == "null" and table.isfrozen(null))
assert(json.encode({}) == "[]" and json.encode(json.object({})) == "{}")
assert(json.encode(json.object({ a = json.null })) == '{"a":null}')
assert(json.encode(table.clone(json.decode("{}"))) == "{}")
local emptied = json.decode('{"a":1}')
emptied.a = nil
assert(json.encode({ inner = emptied }) == '{"inner":{}}')
local twice = { 1 }
assert(json.encode({ twice, twice }) == "[[1],[1]]")
local quoted = json.object({ ['a"\n'] = 1 })
assert(json.encode({ quoted, { inner = quoted } }) == '[{"a\\"\\n":1},{"inner":{"a\\"\\n":1}}]')

-- What is no JSON, and in which line.
local rejections: { [string]: number } = {
	[""] = 1,
	["\u{FEFF}1"] = 1,
	["[1,]"] = 1,
	['{"a":1,}'] = 1,
	["1 2"] = 1,
	["\n\n[1\n2]"] = 4,
	["01"] = 1,
	["+1"] = 1,
	[".5"] = 1,
	["1."] = 1,
	["1e"] = 1,
	["NaN"] = 1,
	["\n1e999"] = 2,
	["\n-1e999"] = 2,
	["'a'"] = 1,
	['"\\x"'] = 1,
	['"\\ud800"'] = 1,
	['"\\udc00"'] = 1,
	['"\\ud800\\u0041"'] = 1,
	['"\\u12g4"'] = 1,
	['"a'] = 1,
	['"\n"'] = 1,
	['\n"\xff"'] = 2,
	['"\xed\xa0\x80"'] = 1,
	["{1:2}"] = 1,
	['{"a"}'] = 1,
	["[1}"] = 1,
	["\0"] = 1,
	["\v1"] = 1,
	["tru"] = 1,
}
for text, line in rejections do
	refused(`Invalid JSON in line {line}:`, json.decode, text)
end
assert(json.decode(string.rep("[", 128) .. string.rep("]", 128)))
refused("at most 128", json.decode, string.rep("[", 129) .. string.rep("]", 129))
refused("Expected a text", json.decode, 3)

-- What cannot be written.
local cycle: { any } = {}
cycle[1] = { cycle }
local deep = {}
for _ = 1, 128 do
	deep = { deep } :: any
end
local unwritable: { { any } } = {
	{ 0 / 0, "finite" },
	{ 1 / 0, "finite" },
	{ { 1, nil, 3 } :: any, "hole" },
	{ { [2] = 1 }, "hole" },
	{ { [1.5] = 1 }, "hole" },
	{ { 1, a = 2 } :: any, "mixes" },
	{ json.object({ 1 } :: any), "mixes" },
	{ { [true] = 1 }, "boolean" },
	{ "\xff", "UTF-8" },
	{ { ["\xff"] = 1 }, "UTF-8" },
	{ print, "function" },
	{ cycle, "itself" },
	{ deep, "128" },
	{ buffer.create(1), "buffer" },
	{ vector.create(1, 2, 3), "vector" },
}
for _, case in unwritable do
	refused(case[2], json.encode, case[1])
end
