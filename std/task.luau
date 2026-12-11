--!strict
export type Task = { read status: string }
export type TaskLibrary = {
	read spawn: <A...>(fn: (A...) -> (), A...) -> Task,
	read defer: <A...>(fn: (A...) -> (), A...) -> Task,
	read delay: <A...>(seconds: number, fn: (A...) -> (), A...) -> Task,
	read wait: (seconds: number?) -> number,
	read join: (task: Task) -> string,
	read checkpoint: () -> (),
	read cancel: (task: Task) -> (),
}
-- End public types
-- Installed before seal. Scheduler admission and timing are owned by D.
local create, resume, close = coroutine.create, coroutine.resume, coroutine.close
local managed = setmetatable({}, { __mode = "k" })
local ids = setmetatable({}, { __mode = "k" })
local waiting = {}
local active: thread? = nil

coroutine.resume = function<A..., R...>(co: thread, ...: A...): (boolean, R...)
	if managed[co] then
		error("Managed coroutine")
	end
	return resume(co, ...)
end
coroutine.close = function(co)
	if managed[co] then
		error("Managed coroutine")
	end
	return close(co)
end

return function(admit, arm, cancel, reportError, threads, checkpoint, joinTask)
	local function driver(fn, ...)
		local co: thread
		if select("#", ...) == 0 then
			co = create(fn)
		else
			local args = table.pack(...)
			co = create(function()
				fn(table.unpack(args, 1, args.n))
			end)
		end
		managed[co] = true
		local function run(...)
			active = co
			local ok, token = resume(co, ...)
			active = nil
			if not ok then
				reportError(co, token)
			end
			if coroutine.status(co) == "dead" then
				return true
			end
			if token ~= waiting then
				error("Unexpected managed yield")
			end
			return false
		end
		threads[run] = co
		return run
	end

	local function schedule(mode, delay, fn, ...)
		if not active or coroutine.running() ~= active then
			error("Task requires managed caller")
		end
		if type(fn) ~= "function" then
			error("Expected task function")
		end
		local args = table.pack(...)
		local state = { status = "ready" }
		local meta = { __index = state }
		local handle = table.freeze(setmetatable({}, meta))
		meta.__metatable = "protected"
		table.freeze(meta)
		ids[handle] = 0 -- reserve the weak-table entry before publishing the task
		ids[handle] = admit(
			driver(function()
				fn(table.unpack(args, 1, args.n))
			end),
			state,
			mode,
			delay
		)
		return handle
	end
	local task: TaskLibrary = {
		spawn = function(fn, ...)
			return schedule(0, 0, fn, ...)
		end,
		defer = function(fn, ...)
			return schedule(1, 0, fn, ...)
		end,
		delay = function(seconds, fn, ...)
			return schedule(2, seconds, fn, ...)
		end,
		wait = function(seconds)
			if not active or coroutine.running() ~= active or not coroutine.isyieldable() then
				error("Wait requires a running managed coroutine")
			end
			arm(if seconds == nil then 0 else seconds)
			return coroutine.yield(waiting)
		end,
		join = function(handle)
			if not active or coroutine.running() ~= active or not coroutine.isyieldable() then
				error("Join requires a running managed coroutine")
			end
			local id = ids[handle]
			if not id then
				error("Invalid task handle")
			end
			local status = handle.status
			if status == "completed" or status == "cancelled" or status == "failed" then
				return status
			end
			joinTask(id)
			return coroutine.yield(waiting)
		end,
		checkpoint = function()
			if not active or coroutine.running() ~= active or not coroutine.isyieldable() then
				error("Checkpoint requires a running managed coroutine")
			end
			checkpoint()
			coroutine.yield(waiting)
		end,
		cancel = function(handle)
			local id = ids[handle]
			if not id then
				error("Invalid task handle")
			end
			cancel(id)
		end,
	}
	local function wrapAsync(start, reject)
		return function(...)
			if not active or coroutine.running() ~= active or not coroutine.isyieldable() then
				error("Async call requires a yieldable managed coroutine")
			end
			start(...)
			local ok, result = coroutine.yield(waiting)
			if not ok then
				reject(result)
			end
			return result
		end
	end
	local function waitSignal(armSignal, timeout)
		if not active or coroutine.running() ~= active or not coroutine.isyieldable() then
			error("Signal wait requires a yieldable managed coroutine")
		end
		armSignal(timeout)
		local ok, result = coroutine.yield(waiting)
		if not ok then
			error(result, 0)
		end
		return table.unpack(result, 1, result.n)
	end
	return table.freeze(task), driver, wrapAsync, waitSignal
end
