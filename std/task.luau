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
local yield, unpack = coroutine.yield, table.unpack

-- What the scheduler holds until a task starts: a function, its arguments and the cell of its
-- handle. The listeners of one event share a job.
type Job = { n: number, cell: Cell?, [number]: any }
-- What a handle shows. It never leads to the job, whose values can refer to the handle.
type Cell = { status: string }

-- Coroutines that run one task after another. The scheduler reads `running` to know whether a
-- script waits in its own task, and never ends one that is idle.
type Executors = { running: thread | false, idle: { thread } }
local capacity = 64
local managed: { [thread]: boolean } = setmetatable({}, { __mode = "k" }) :: any
local ids = setmetatable({}, { __mode = "k" })

-- `wait`, `checkpoint` and `joinTask` suspend natively. The scheduler verifies the coroutine. `fail`
-- raises an error of the host with a code.
return function(admit, wait, cancel, reportError, checkpoint, joinTask, import, fail)
	coroutine.resume = function<A..., R...>(co: thread, ...: A...): (boolean, R...)
		if managed[co] then
			fail("runtime", "Managed coroutine")
		end
		return resume(co, ...)
	end
	coroutine.close = function(co)
		if managed[co] then
			fail("runtime", "Managed coroutine")
		end
		return close(co)
	end

	-- Parking a finished task must not need memory, so the slots exist from the start.
	local executors: Executors = { running = false, idle = table.create(capacity) :: any }
	local idle, spare = executors.idle, 0
	-- What an executor yields between two tasks. No script can reach it.
	local parked = table.freeze({})

	local function perform(fn, ...)
		fn(...)
	end

	-- The frame of a task is gone when its executor parks, so nothing of the task stays behind.
	local function serve()
		while true do
			perform(yield(parked))
		end
	end

	-- Run a task until its next wait and report whether it ended. An executor that fails, or that the
	-- scheduler interrupts, does not get back to the reserve.
	local function run(co: thread, job: Job?, ...): boolean
		local cell = job and job.cell
		executors.running = co
		if cell then
			cell.status = "running"
		end

		local ok, reason = resume(co, ...)
		if not ok then
			reportError(co, reason)
		end
		executors.running = false

		local ended = reason == parked
		if ended and spare < capacity then
			spare += 1
			idle[spare] = co
		end
		if cell then
			cell.status = if ended then "completed" else "waiting"
		end
		return ended
	end

	local function open(): thread
		local co = create(serve)
		managed[co] = true
		resume(co)
		return co
	end

	-- Start a task and return its executor if it waits. A listener receives its identity first.
	local function start(job: Job, listener: number?): thread?
		local co: thread
		if spare > 0 then
			co = idle[spare]
			idle[spare] = nil
			spare -= 1
		else
			co = open()
		end

		local ended
		if listener then
			ended = run(co, job, job[1], listener, unpack(job, 2, job.n))
		else
			ended = run(co, job, unpack(job, 1, job.n))
		end
		return if ended then nil else co
	end

	local function schedule(mode, delay, fn, ...)
		if type(fn) ~= "function" then
			fail("argument", "Expected task function")
		end

		local cell: Cell = { status = "ready" }
		local meta = { __index = cell }
		local handle = table.freeze(setmetatable({}, meta))
		meta.__metatable = "protected"
		table.freeze(meta)
		ids[handle] = 0 -- reserve the weak-table entry before publishing the task
		ids[handle] = admit({ n = select("#", ...) + 1, cell = cell, fn, ... }, mode, delay)
		return handle
	end

	local function identify(handle): number
		local id = ids[handle]
		if not id then
			fail("argument", "Invalid task handle")
		end

		return id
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
		wait = wait,
		join = function(handle)
			local id = identify(handle)
			local status = handle.status

			if status == "completed" or status == "cancelled" or status == "failed" then
				return status
			end
			return joinTask(id)
		end,
		checkpoint = checkpoint,
		cancel = function(handle)
			cancel(identify(handle))
		end,
	}

	-- The host starts a module here, so that the task itself imports it.
	local function launch(id: string, ...)
		local entry = import(id)
		if type(entry) ~= "function" then
			fail("moduleLoad", `Module {id} does not return a function`)
		end
		entry(...)
	end

	return table.freeze(task), executors, table.pack, start, run, launch
end
