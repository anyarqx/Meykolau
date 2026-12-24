--!strict
export type Connection = { read connected: boolean, read disconnect: (self: Connection) -> () }
export type Signal<T...> = {
	read connect: (self: Signal<T...>, fn: (T...) -> ()) -> Connection,
	read once: (self: Signal<T...>, fn: (T...) -> ()) -> Connection,
	read wait: (self: Signal<T...>, timeout: number?) -> T...,
}
export type SignalSource<T...> = {
	read event: Signal<T...>,
	read emit: (self: SignalSource<T...>, T...) -> (),
	read close: (self: SignalSource<T...>) -> (),
}
export type SignalLibrary = { read new: <T...>() -> SignalSource<T...> }
-- End public types
-- The host owns context cleanup and admits all listener tasks in a single call.
return function(driver, subscribe, unsubscribe, admit, waitSignal, arm, closeWait, guard)
	type Packed = { n: number, [number]: unknown }
	type Listener<T...> = {
		fn: ((T...) -> ())?,
		once: boolean,
		reserved: boolean,
		live: boolean,
		id: number,
		prev: Listener<T...>?,
		next: Listener<T...>?,
	}
	-- Identities grow, so this is the order of arrival.
	local function arrivals(waiters: { [number]: boolean }): { number }
		local ids = {}
		for id in waiters do
			table.insert(ids, id)
		end
		table.sort(ids)
		return ids
	end
	local function create<T...>(): (SignalSource<T...>, () -> boolean)
		local first: Listener<T...>? = nil
		local last: Listener<T...>? = nil
		local function unlink(item: Listener<T...>)
			local prev, nextItem = item.prev, item.next
			if prev then
				prev.next = nextItem
			else
				first = nextItem
			end
			if nextItem then
				nextItem.prev = prev
			else
				last = prev
			end
			item.prev, item.next = nil, nil
			item.live = false
			item.fn = nil
		end
		local waiters: { [number]: boolean } = {}
		local closed = false
		local function connect(fn: (T...) -> (), once: boolean): Connection
			if closed or type(fn) ~= "function" then
				error("Invalid signal subscription")
			end
			local item: Listener<T...> = {
				fn = fn,
				once = once,
				reserved = false,
				live = true,
				id = 0,
				prev = last,
				next = nil,
			}
			local function detach()
				if item.live then
					unlink(item)
				end
			end
			local function disconnect()
				if item.live then
					unsubscribe(item.id)
					detach()
				end
			end
			local mt = {
				__index = function(_, name): boolean | (() -> ())
					if name == "connected" then
						return item.live
					end
					if name == "disconnect" then
						return disconnect
					end
					error("Unknown connection member")
				end,
			}
			local connection = table.freeze(setmetatable({}, mt))
			mt.__metatable = "protected"
			table.freeze(mt)
			if last then
				last.next = item
			else
				first = item
			end
			last = item
			local ok, id = pcall(subscribe, detach)
			if not ok then
				detach()
				error(id, 0)
			end
			item.id = id
			-- __index implements connected and disconnect on the frozen proxy.
			return (connection :: unknown) :: Connection
		end
		local event: Signal<T...> = table.freeze({
			connect = function(_, fn)
				return connect(fn, false)
			end,
			once = function(_, fn)
				return connect(fn, true)
			end,
			wait = function(_, timeout: number?)
				if closed then
					error("Signal closed")
				end
				local function register(duration: number?)
					local id = arm(waiters, duration)
					waiters[id] = true
				end
				local waitFor = (waitSignal :: unknown) :: (typeof(register), number?) -> T...
				return waitFor(register, timeout)
			end,
		})
		local function emit(_, ...: T...)
			if closed then
				error("Signal closed")
			end
			if not first and next(waiters) == nil then
				return
			end
			-- Luau's table.pack signature models homogeneous packs. The private table
			-- below carries this one heterogeneous argument pack until dispatch.
			local pack = (table.pack :: unknown) :: (T...) -> Packed
			local unpackArgs = (table.unpack :: unknown) :: (Packed, number, number) -> T...
			local args = pack(...)
			local jobs, ids, reserved: { Listener<T...> } = {}, {}, {}
			local cursor = first
			while cursor do
				local item = cursor
				cursor = item.next
				if not item.reserved then
					table.insert(ids, item.id)
					if item.once then
						table.insert(reserved, item)
					end
					table.insert(
						jobs,
						driver(function()
							if not item.live then
								return
							end
							local fn = assert(item.fn)
							if item.once then
								unsubscribe(item.id)
								unlink(item)
							end
							fn(unpackArgs(args, 1, args.n))
						end)
					)
				end
			end
			admit(jobs, ids, arrivals(waiters), args)
			table.clear(waiters)
			for _, item in reserved do
				item.reserved = true
			end
		end
		local function close()
			guard()
			if closed then
				return
			end
			for _, id in arrivals(waiters) do
				closeWait(id)
			end
			table.clear(waiters)
			while true do
				local item = first
				if not item then
					break
				end
				unsubscribe(item.id)
				unlink(item)
			end
			closed = true
		end
		return table.freeze({ event = event, emit = emit, close = close }),
			function()
				return first == nil and next(waiters) == nil
			end
	end
	local function new<T...>(): SignalSource<T...>
		guard()
		local source = create()
		return source
	end
	local api: SignalLibrary = table.freeze({ new = new })
	return api,
		function(source, fn)
			source.event:connect(fn)
		end,
		function(source, ...)
			source:emit(...)
		end,
		function(source)
			source:close()
		end,
		function(collectible: boolean)
			local source, idle = create()
			if not collectible then
				return source
			end
			local weak = setmetatable({}, { __mode = "v" })
			return {
				event = source.event,
				emit = source.emit,
				close = source.close,
				observer = function()
					local event = weak[1]
					if not event then
						event = table.freeze(table.clone(source.event))
						weak[1] = event
					end
					return event
				end,
				abandoned = function()
					return weak[1] == nil and idle()
				end,
			}
		end
end
