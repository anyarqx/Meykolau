--!strict
export type Json = {
	--- Read a JSON text. Null arrives as `json.null`, and an object keeps being one when it is empty.
	--- An integer above 2^53 loses precision.
	read decode: (text: string) -> any,
	--- Write a value. An empty table is a list, and `json.object({})` is an empty object. The order of
	--- the fields is not defined.
	read encode: (value: any) -> string,
	--- What null is in a table, because nil would remove the field.
	read null: any,
	--- A copy that is written as an object, even if it is empty.
	read object: (fields: { [string]: any }) -> { [string]: any },
}
-- End public types
-- The host passes `fail`, which raises an error with a code.
local fail: (code: string, message: string) -> ...never = ...

local byte, find, sub, char = string.byte, string.find, string.sub, utf8.char
local maxDepth = 128

local nullShape = {
	__tostring = function()
		return "null"
	end,
} :: any
local null = table.freeze(setmetatable({}, nullShape))
nullShape.__metatable = "protected"
table.freeze(nullShape)

-- Marks an object. A copy made with `table.clone` keeps it.
local objectShape = table.freeze({})

local function invalid(text: string, at: number, expected: string): ...never
	local _, breaks = string.gsub(sub(text, 1, at - 1), "\n", "")
	local found = if at > #text then " before the end of the text" else ""
	return fail("json", `Invalid JSON in line {breaks + 1}: expected {expected}{found}`)
end

-- The first byte that is not white space, and its position.
local function skip(text: string, at: number): (number, number?)
	local next = byte(text, at)
	while next == 32 or next == 10 or next == 13 or next == 9 do
		at += 1
		next = byte(text, at)
	end
	return at, next
end

local escapes = {
	[34] = '"',
	[92] = "\\",
	[47] = "/",
	[98] = "\b",
	[102] = "\f",
	[110] = "\n",
	[114] = "\r",
	[116] = "\t",
}

local function readUnit(text: string, at: number): number
	if not find(text, "^%x%x%x%x", at) then
		invalid(text, at, "four hexadecimal digits")
	end
	return tonumber(sub(text, at, at + 3), 16) :: number
end

-- Each reader starts at the first byte of its value and returns the position after it.
local function readString(text: string, at: number): (string, number)
	at += 1
	local parts: { string }? = nil
	while true do
		local stop = find(text, '["\\\0-\31]', at)
		if not stop then
			invalid(text, #text + 1, "the end of a string")
		end
		local last = stop :: number
		local mark = byte(text, last)
		if mark == 34 then
			local rest = sub(text, at, last - 1)
			if not parts then
				return rest, last + 1
			end
			table.insert(parts, rest)
			return table.concat(parts), last + 1
		elseif mark ~= 92 then
			invalid(text, last, "an escaped control character")
		end

		local known = parts or {}
		parts = known
		table.insert(known, sub(text, at, last - 1))
		local letter = byte(text, last + 1)
		if letter == 117 then
			local unit = readUnit(text, last + 2)
			at = last + 6
			if unit >= 0xD800 and unit < 0xE000 then
				local low = if unit < 0xDC00 and sub(text, at, at + 1) == "\\u" then readUnit(text, at + 2) else 0
				if low < 0xDC00 or low >= 0xE000 then
					invalid(text, last, "a complete surrogate pair")
				end
				unit = 0x10000 + (unit - 0xD800) * 0x400 + (low - 0xDC00)
				at += 6
			end
			table.insert(known, char(unit))
		else
			local plain = letter and escapes[letter]
			if not plain then
				invalid(text, last, "a known escape")
			end
			table.insert(known, plain :: string)
			at = last + 2
		end
	end
end

local function readDigits(text: string, at: number): number
	local _, last = find(text, "^%d+", at)
	if not last then
		invalid(text, at, "a digit")
	end
	return last :: number + 1
end

local function readNumber(text: string, start: number): (number, number)
	local at = if byte(text, start) == 45 then start + 1 else start
	at = if byte(text, at) == 48 then at + 1 else readDigits(text, at)
	if byte(text, at) == 46 then
		at = readDigits(text, at + 1)
	end
	local mark = byte(text, at)
	if mark == 101 or mark == 69 then
		local sign = byte(text, at + 1)
		at = readDigits(text, if sign == 43 or sign == 45 then at + 2 else at + 1)
	end

	local value = tonumber(sub(text, start, at - 1)) :: number
	if value == math.huge or value == -math.huge then
		invalid(text, start, "a number in the range of a double")
	end
	return value, at
end

local readValue: (text: string, at: number, first: number?, depth: number) -> (any, number)

local function readObject(text: string, at: number, depth: number): (any, number)
	local fields = setmetatable({}, objectShape) :: any
	local next
	at, next = skip(text, at + 1)
	if next == 125 then
		return fields, at + 1
	end

	while true do
		if next ~= 34 then
			invalid(text, at, "a field name")
		end
		local name, value
		name, at = readString(text, at)
		at, next = skip(text, at)
		if next ~= 58 then
			invalid(text, at, "a colon")
		end
		at, next = skip(text, at + 1)
		value, at = readValue(text, at, next, depth)
		fields[name] = value

		at, next = skip(text, at)
		if next == 125 then
			return fields, at + 1
		elseif next ~= 44 then
			invalid(text, at, "a comma or the end of an object")
		end
		at, next = skip(text, at + 1)
	end
end

local function readList(text: string, at: number, depth: number): (any, number)
	local items = {}
	local next
	at, next = skip(text, at + 1)
	if next == 93 then
		return items, at + 1
	end

	while true do
		local value
		value, at = readValue(text, at, next, depth)
		table.insert(items, value)

		at, next = skip(text, at)
		if next == 93 then
			return items, at + 1
		elseif next ~= 44 then
			invalid(text, at, "a comma or the end of a list")
		end
		at, next = skip(text, at + 1)
	end
end

readValue = function(text: string, at: number, first: number?, depth: number): (any, number)
	if first == 34 then
		return readString(text, at)
	elseif first == 123 or first == 91 then
		if depth == maxDepth then
			invalid(text, at, `at most {maxDepth} levels`)
		end
		if first == 123 then
			return readObject(text, at, depth + 1)
		end
		return readList(text, at, depth + 1)
	elseif first == 45 or (first and first >= 48 and first <= 57) then
		return readNumber(text, at)
	elseif first == 116 and sub(text, at, at + 3) == "true" then
		return true, at + 4
	elseif first == 102 and sub(text, at, at + 4) == "false" then
		return false, at + 5
	elseif first == 110 and sub(text, at, at + 3) == "null" then
		return null, at + 4
	end
	return invalid(text, at, "a value")
end

local function decode(text: string): any
	if type(text) ~= "string" then
		fail("json", "Expected a text to read")
	end
	local length, wrong = utf8.len(text)
	if not length then
		invalid(text, wrong :: number, "valid UTF-8")
	end

	local at, first = skip(text, 1)
	local value
	value, at = readValue(text, at, first, 0)
	at, first = skip(text, at)
	if first then
		invalid(text, at, "nothing after the value")
	end
	return value
end

local function refuse(reason: string): ...never
	return fail("json", `Cannot write JSON: {reason}`)
end

local replacements: { [string]: string } = { ['"'] = '\\"', ["\\"] = "\\\\" }
for code = 0, 31 do
	replacements[char(code)] = string.format("\\u%04x", code)
end
local short: { [string]: string } = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
for name, plain in short do
	replacements[plain] = "\\" .. name
end

-- `tail` closes the text, so that a field name takes its colon along.
local function quote(text: string, tail: string): string
	-- Most texts are plain ASCII, and one search tells.
	if find(text, '["\\\0-\31\128-\255]') then
		if not utf8.len(text) then
			refuse("a text is not valid UTF-8")
		end
		text = string.gsub(text, '["\\\0-\31]', replacements)
	end
	return '"' .. text .. tail
end

-- What one call of `encode` writes and remembers.
type Writer = {
	parts: { string },
	-- Tables around the value, which cannot contain themselves.
	open: { [any]: boolean },
	-- Field names as they are written. Objects of one list usually share them.
	names: { [string]: string },
}

local writeValue: (to: Writer, value: any, depth: number) -> ()

-- `next` visits what the table holds, whatever its metatable says.
local function writeObject(to: Writer, fields: any, depth: number)
	local parts, names = to.parts, to.names
	local separator = "{"
	for name, value in next, fields do
		if type(name) ~= "string" then
			refuse(
				if type(name) == "number"
					then "a table mixes list items and fields"
					else `a key is a {type(name)} and not a text`
			)
		end
		local written = names[name]
		if not written then
			written = quote(name, '":')
			names[name] = written
		end
		table.insert(parts, separator)
		table.insert(parts, written)
		writeValue(to, value, depth)
		separator = ","
	end
	table.insert(parts, if separator == "{" then "{}" else "}")
end

local function writeList(to: Writer, items: any, depth: number)
	local count = 0
	for key in next, items do
		if type(key) ~= "number" then
			refuse(
				if type(key) == "string"
					then "a table mixes list items and fields"
					else `a key is a {type(key)} and not a text`
			)
		end
		count += 1
	end

	local parts = to.parts
	table.insert(parts, "[")
	for index = 1, count do
		local value = rawget(items, index)
		if value == nil then
			refuse("a list has a hole")
		end
		if index > 1 then
			table.insert(parts, ",")
		end
		writeValue(to, value, depth)
	end
	table.insert(parts, "]")
end

writeValue = function(to: Writer, value: any, depth: number)
	local parts, kind = to.parts, type(value)
	if kind == "string" then
		table.insert(parts, quote(value, '"'))
	elseif kind == "number" then
		if value ~= value or value == math.huge or value == -math.huge then
			refuse("a number is not finite")
		end
		table.insert(parts, tostring(value))
	elseif kind == "boolean" then
		table.insert(parts, if value then "true" else "false")
	elseif kind ~= "table" then
		refuse(`it has no {typeof(value)}`)
	elseif rawequal(value, null) then
		table.insert(parts, "null")
	else
		local open = to.open
		if open[value] then
			refuse("a table contains itself")
		elseif depth == maxDepth then
			refuse(`a table is nested more than {maxDepth} levels`)
		end
		open[value] = true
		local key = next(value)
		if getmetatable(value) == objectShape or type(key) == "string" then
			writeObject(to, value, depth + 1)
		else
			writeList(to, value, depth + 1)
		end
		open[value] = nil
	end
end

local function encode(value: any): string
	local to: Writer = { parts = {}, open = {}, names = {} }
	writeValue(to, value, 0)
	return table.concat(to.parts)
end

local json: Json = table.freeze({
	decode = decode,
	encode = encode,
	null = null,
	object = function(fields)
		if type(fields) ~= "table" then
			fail("json", "Expected a table of fields")
		end
		local copy = {}
		for name, value in next, fields do
			copy[name] = value
		end
		return setmetatable(copy, objectShape) :: any
	end,
})
return json
