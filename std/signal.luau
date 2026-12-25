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
return function(subscribeHosted, openOrigin, unsubscribe, admit, arm, closeWait, guard, fail)
	-- What an event delivers: `deliver` and the arguments. The listeners and the waits share it.
	type Job = { n: number, [number]: unknown }

	-- A function that the host issues. Its collection tells that no script can listen anymore.
	type Observer = () -> ()
	type Subscribe = () -> number
	type Listener<T...> = {
		fn: ((T...) -> ())?,
		once: boolean,
		reserved: boolean,
		live: boolean,
		id: number,
		observer: Observer?,
		unlink: (Listener<T...>) -> (),
		prev: Listener<T...>?,
		next: Listener<T...>?,
	}

	-- The source and its event hold the port, and a listener or a connection does not. The host
	-- therefore learns from the collection of `subscribe` that the listeners are done.
	type Port = { subscribe: Subscribe?, closed: boolean }
	-- The host finds a listener here. An entry keeps neither the listener nor its signal alive.
	-- Luau has no type for listeners of different events, so `unlink` takes the entry itself.
	type Entry = { unlink: (any) -> () }
	local listeners: { [number]: Entry } = setmetatable({}, { __mode = "v" }) :: any

	local function detach(id: number)
		local item = listeners[id]
		if item then
			item.unlink(item)
		end
	end

	local function disconnect(id: number)
		if listeners[id] then
			unsubscribe(id)
			detach(id)
		end
	end

	-- Identities grow, so this is the order of arrival.
	local function arrivals(waiters: { [number]: boolean }): { number }
		local ids = {}
		for id in waiters do
			table.insert(ids, id)
		end

		table.sort(ids)
		return ids
	end
	local function create<T...>(subscribe: Subscribe?)
		local port: Port = { subscribe = subscribe, closed = false }
		local first: Listener<T...>? = nil
		local last: Listener<T...>? = nil
		local waiters: { [number]: boolean } = {}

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
			item.observer = nil
			listeners[item.id] = nil
		end

		local function connect(fn: (T...) -> (), once: boolean, observer: Observer?): Connection
			if port.closed then
				fail("closed", "Signal closed")
			end

			if type(fn) ~= "function" then
				fail("argument", "Expected listener function")
			end
			local subscribe: Subscribe = port.subscribe or openOrigin()
			port.subscribe = subscribe
			local item: Listener<T...> = {
				fn = fn,
				once = once,
				reserved = false,
				live = true,
				id = 0,
				observer = observer,
				unlink = unlink,
				prev = last,
				next = nil,
			}

			-- The connection knows only the identity, because the function of a listener can refer
			-- to its own signal and would keep it.
			local id = 0
			local function stop()
				disconnect(id)
			end

			local mt = {
				__index = function(_, name): boolean | (() -> ())
					if name == "connected" then
						return listeners[id] ~= nil
					end

					if name == "disconnect" then
						return stop
					end
					return fail("argument", "Unknown connection member")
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
			local ok, reason = pcall(function()
				id = subscribe()
				item.id = id
				listeners[id] = (item :: unknown) :: Entry
			end)

			if not ok then
				if id ~= 0 then
					unsubscribe(id)
				end

				unlink(item)
				error(reason, 0)
			end
			-- __index implements connected and disconnect on the frozen proxy.
			return (connection :: unknown) :: Connection
		end

		-- Suspends until an event arrives. The waiting call holds the observer meanwhile.
		local function await(_: Observer?, timeout: number?): T...
			local waitFor = (arm :: unknown) :: (typeof(waiters), boolean, number?) -> Job
			local job = waitFor(waiters, port.closed, timeout)
			local unpackArgs = (table.unpack :: unknown) :: (Job, number, number) -> T...
			return unpackArgs(job, 2, job.n)
		end

		local function open(observer: Observer?): Signal<T...>
			return table.freeze({
				connect = function(_, fn)
					return connect(fn, false, observer)
				end,
				once = function(_, fn)
					return connect(fn, true, observer)
				end,
				wait = function(_, timeout: number?)
					return await(observer, timeout)
				end,
			})
		end

		-- Runs in the task of one listener. It holds the port, so the signal stays alive until every
		-- event that it emitted arrived.
		local function deliver(id: number, ...: T...)
			local item = (listeners[id] :: unknown) :: Listener<T...>?
			if port.closed or not item then
				return
			end

			local fn = assert(item.fn)
			if item.once then
				unsubscribe(id)
				unlink(item)
			end

			fn(...)
		end

		local function emit(_, ...: T...)
			if port.closed then
				fail("closed", "Signal closed")
			end

			if not first and next(waiters) == nil then
				return
			end

			local ids: { number } = {}
			local reserved: { Listener<T...> } = {}
			local cursor = first
			while cursor do
				local item = cursor
				cursor = item.next
				if not item.reserved then
					table.insert(ids, item.id)

					if item.once then
						table.insert(reserved, item)
					end
				end
			end

			-- Luau's table.pack signature models homogeneous packs.
			local pack = (table.pack :: unknown) :: (typeof(deliver), T...) -> Job
			admit(ids, arrivals(waiters), pack(deliver, ...))
			table.clear(waiters)
			for _, item in reserved do
				item.reserved = true
			end
		end

		local function close()
			guard()
			if port.closed then
				return
			end

			-- A signal can end while the heap is full, so this allocates nothing. The host restores
			-- the order of arrival.
			local fresh = true
			for id in waiters do
				closeWait(id, fresh)
				fresh = false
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
			port.closed = true
		end

		return {
			open = open,
			connect = connect,
			emit = emit,
			close = close,
			first = function()
				return first
			end,
		}
	end

	local function new<T...>(): SignalSource<T...>
		guard()
		local source = create()
		return table.freeze({ event = source.open(), emit = source.emit, close = source.close })
	end
	local api: SignalLibrary = table.freeze({ new = new })

	-- Signals of the host. It holds the producer side, and scripts receive only the observer.
	type Hosted = {
		first: () -> Listener<...any>?,
		open: (Observer?) -> Signal<...any>,
		event: Signal<...any>?,
		issued: { event: Signal<...any>?, observer: Observer? },
	}

	local weak = { __mode = "v" }
	local function newHosted()
		local source = create(subscribeHosted)
		return {
			connect = source.connect,
			emit = source.emit,
			close = source.close,
			first = source.first,
			open = source.open,
			event = nil,
			issued = setmetatable({}, weak),
		}
	end

	-- Return the observer that scripts share, or nothing if a new one needs a token of the host.
	local function observe(source: Hosted, collectible: boolean, token: Observer?)
		if not collectible then
			source.event = source.event or source.open()
			return source.event
		end

		local issued = source.issued
		if issued.event then
			return issued.event
		end

		-- A connected listener can outlive the table that it came from and still holds its token.
		local observer = issued.observer or token
		if not observer then
			return nil
		end

		if observer == token then
			local item = source.first()
			while item do
				item.observer = observer
				item = item.next
			end

			issued.observer = observer
		end
		issued.event = source.open(observer)
		return issued.event
	end

	return api,
		newHosted,
		observe,
		function(source, fn)
			source.connect(fn, false, source.issued.observer)
		end,
		function(source, ...)
			source.emit(nil, ...)
		end,
		function(source)
			source.close()
		end,
		detach
end
