module meykolau.vm;

import meykolau.native;
import meykolau.compiler;
import meykolau.schema;
import meykolau.limits : Meter, Rate;
import core.memory : GC;
import core.time : Duration, MonoTime, msecs;
import core.thread : NativeThread = Thread;
import core.stdc.stdlib : abort;
import std.algorithm : min, canFind;
import std.math : isFinite, trunc;
import std.string : toStringz, fromStringz;
import std.traits;
import std.typecons : Nullable, Tuple, isTuple;
import std.meta : AliasSeq;

import std.sumtype : SumType, match;

/// A userdata handle whose native type the host has not checked.
alias OpaqueUserdata = Ref!(Tag.userdata);
/// Any Luau value. References inside it are owned handles.
alias Value = SumType!(typeof(null), bool, double, ByteString, Vector, Table,
        Function, OpaqueUserdata, Thread, Buffer);

public import meykolau.schema : Vector, ByteString;

/// Several results of one call, as in `fn.call!(Returns!(bool, string))()`.
alias Returns(T...) = Tuple!T;
/// Transfer all independent retentions in a single callback result to its destination.
@ResultTransfer struct Transferred(T)
{
    static assert(ownsReferences!T, "Transfer requires a retention-bearing result");
    alias Result = T;
    T value;
}

/// Return fresh handles from a callback without keeping a retention in D.
Transferred!T transfer(T)(T value)
{
    return Transferred!T(value);
}

/// A script-owned representation may supply stable, VM-local keys and sealed logical subtypes.
interface NominalObject
{
    /// The only VM that can publish this object.
    VM bindingVM();
    /// Unique among the live objects of its D class in that VM.
    ulong bindingKey() const nothrow @nogc;
    /// Name of a shape registered with `VM.registerShape`.
    string bindingType();
}

/// A declaration together with the code that reads its arguments and appends its results.
struct ManualBinding
{
    Declaration declaration;
    /// The call, or the getter of a property.
    void delegate(CallContext) invoke;
    /// The setter of a writable property.
    void delegate(CallContext) write;
    /// A resolver returns a VM-local function. After its Luau call returns, this
    /// adapter validates the live receiver and publishes the declared results.
    void delegate(CallContext) finish;
}

private struct BoundMember
{
    ManualBinding binding;
    Function method;
}

private struct BoundShape
{
    bool[string] declared;
    TypeInfo representation;
    string base;
    BoundMember[string] members;
}

/// One raw entry of `Table.snapshot`. The holder releases it.
struct TableEntry
{
    Value key, value;
    void release()
    {
        releaseConverted(key);
        releaseConverted(value);
    }
}

/// Coalescing single-consumer event. A post before wait remains signalled.
final class WakeSignal
{
    import core.sync.event : Event;

    private Event event;
    this()
    {
        event.initialize(false, false);
        GC.setAttr(cast(void*) this, GC.BlkAttr.NO_MOVE);
    }

    package(meykolau) void notify() nothrow @nogc
    {
        event.setIfInitialized();
    }

    /// Sleep until a notification or the timeout, and report whether one arrived.
    bool wait(Duration timeout)
    {
        require(timeout >= Duration.zero, Failure.argument, "Negative wake timeout");
        return event.wait(timeout);
    }
}

/// Independently owned, one-way cancellation request. Safe to signal from a worker.
final class Cancellation
{
    private Token state;
    private CancellationQueue queue;
    private Cancellation next;
    /// Identity of the task that the queue consumer must retire. Zero stands for the VM.
    package(meykolau) long task;

    /// Create a token without a scheduler. The host polls it.
    this()
    {
        // The bridge knows the state by its address.
        GC.setAttr(cast(void*) this, GC.BlkAttr.NO_MOVE);
        mx_token_init(&state);
    }

    package(meykolau) this(CancellationQueue queue, long task)
    {
        this();
        this.queue = queue;
        this.task = task;
    }

    /// Deliver requests to a scheduler from now on.
    package(meykolau) void attach(CancellationQueue target) nothrow @nogc
    {
        queue = target;
    }

    /// Ignore every later request. An earlier one stays visible.
    package(meykolau) void retire() nothrow @nogc
    {
        mx_token_settle(&state, TokenState.retired);
    }

    /// Record the request without a delivery. The caller retires the owner itself.
    package(meykolau) bool mark() nothrow @nogc
    {
        return mx_token_settle(&state, TokenState.requested) != 0;
    }

    /// Ask for cancellation. It can be called from any thread, any number of times. A request that
    /// comes after the end of its task has no effect.
    void request() nothrow @nogc
    {
        if (mark && queue)
            queue.push(this);
    }

    /// Whether a request came in time.
    bool requested() nothrow @nogc
    {
        return mx_token_requested(&state) != 0;
    }
}

/// Cancellation requests from any thread for the owner of a scheduler, in no particular order.
///
/// Producers push onto a lock-free stack and the owner detaches the whole stack at once.
/// A token enters at most once in its life. Its own link is therefore enough storage, and
/// a compare-and-swap can never mistake a returning token for an unchanged head. The link
/// belongs to the producer until the swap publishes it and to the owner from then on.
package(meykolau) final class CancellationQueue
{
    import core.atomic : atomicExchange, atomicLoad, cas;

    private shared(Cancellation) head;
    private WakeSignal wake;

    this(WakeSignal wake)
    {
        this.wake = wake;
    }

    private void push(Cancellation token) nothrow @nogc
    {
        shared(Cancellation) newest;
        do
        {
            newest = atomicLoad(head);
            token.next = cast(Cancellation) newest;
        }
        while (!cas(&head, newest, cast(shared) token));
        if (wake)
            wake.notify();
    }

    bool empty() nothrow @nogc
    {
        return atomicLoad(head) is null;
    }

    /// Detach every pending request in constant time. `advance` steps through them.
    Cancellation take() nothrow @nogc
    {
        return empty ? null : cast(Cancellation) atomicExchange(&head, shared(Cancellation).init);
    }

    static Cancellation advance(Cancellation token) nothrow @nogc
    {
        auto following = token.next;
        token.next = null;
        return following;
    }
}

/// Ceilings of one VM. A script that exceeds one receives an error that it can catch, except for
/// the deadline of the outermost call.
struct Limits
{
    /// Luau heap.
    size_t vmBytes = 32 << 20;
    /// One source passed to `execute` or to `Runtime.start`.
    size_t sourceBytes = 1 << 20;
    /// Data copied by one conversion or buffer operation.
    size_t copyBytes = 4 << 20;
    /// Longer `print` output is cut at a character boundary.
    uint logMessageBytes = 2048;
    /// Excess `print` output is discarded and counted. It never fails the script.
    uint logMessagesPerSecond = 128;
    uint logBytesPerSecond = 64 << 10;
    /// Execution time of an outermost call. Nested calls share it.
    Duration deadline = 1000.msecs;
    /// Values copied by one conversion, and how deep they nest.
    uint elements = 65_536;
    uint conversionDepth = 32;
    /// Live native closures, native objects and D handles.
    uint callbacks = 8192;
    uint objects = 4096;
    uint references = 4096;
    /// Values passed to a call and returned by it.
    uint arguments = 64;
    uint results = 64;
    /// Calls from D into Luau that nest through callbacks.
    uint depth = 32;
    /// D memory of closures, objects and `VM.reserveNative`.
    size_t nativeBytes = 16 << 20;
}

/// Counters of one VM.
struct VMStats
{
    /// Luau heap, and how often it asked for more memory.
    size_t currentBytes, peakBytes, growthAttempts;
    /// Live items that count against `Limits`.
    size_t references, objects, callbacks, nativeBytes, peakNativeBytes;
    /// `print` output delivered to the sink, and messages discarded by its limits.
    size_t logBytes, logMessages, logDropped;
}

/// Configuration of a `VM`.
struct VMOptions
{
    Limits limits;
    /// Names that allow bindings marked with the same `@Capability`.
    string[] capabilities;
    /// Receives each line that a script prints.
    void delegate(string) logSink;
    /// Receives the original exception of a failed callback or cleanup on the owner
    /// thread. Scripts only see a generic message. The VM is unavailable meanwhile.
    void delegate(Exception) nativeErrorSink;
}

/// Life of a VM. Registration ends with the first load of a script.
enum Phase
{
    configuring,
    running,
    closing,
    closed
}

/// Advance a counter whose values stay exact as Luau numbers.
package(meykolau) long identity(ref long counter)
{
    require(counter < safeInteger, Failure.limit, "Identity space exhausted");
    return ++counter;
}

/// The error behind a nonzero status of the latest native operation or call.
private LuauException nativeFailure(State* state, int status, string source = "", string trace = "")
{
    int category;
    auto message = diagnosticText(fromStringz(mx_failure(state, &category)));
    Failure kind;
    switch (status)
    {
    case Status.timeout:
        kind = Failure.timeout;
        break;
    case Status.cancelled:
        kind = Failure.cancelled;
        break;
    case Status.outOfMemory:
        kind = Failure.limit;
        break;
    default:
        kind = category >= Failure.min && category <= Failure.max
            ? cast(Failure) category : Failure.runtime;
    }
    return new LuauException(kind, message, source, trace);
}

package(meykolau) T number(T)(double value)
{
    require(isFinite(value), Failure.argument, "Finite number required");
    static if (isIntegral!T)
    {
        require(value == trunc(value) && value >= T.min && value <= T.max
                && value >= -safeInteger && value <= safeInteger,
                Failure.argument, "Integer outside representable range");
    }
    else static if (is(T == float))
        require(value >= -float.max && value <= float.max, Failure.argument,
                "Float outside range");
    return cast(T) value;
}

package(meykolau) struct ModuleBinder
{
    VM vm;
    Table exports;
    void functions(group...)(string name)
    {
        static if (group.length == 1)
            auto fn = vm.binding!(group[0])();
        else
            auto fn = vm.makeClosure(new OverloadGroup!(void, "", group)(vm));
        scope (exit)
            fn.release();
        exports.set(name, fn);
    }

    void namespace(T)(string name)
    {
        static if (is(T == enum))
        {
            if (typeid(T) !in vm.enumerations)
                vm.register!T();
        }
        else if (typeid(T) !in vm.metatables)
            vm.register!T();
        auto table = vm.namespaceTable!T();
        scope (exit)
            table.release();
        exports.set(name, table);
    }

    void constant(T)(string name, T value)
    {
        exports.setValue!true(name, value);
    }
}

/// Everything the VM knows about one published native object.
private struct Registration
{
    Object instance;
    ObjectScope owner;
    /// Serial of the live script wrapper. Zero without one, and always for a host-owned object.
    size_t wrapper;
    /// Host retentions that outlive the wrapper.
    uint leases;
    /// Handles held by reflected fields.
    ReferenceScope[string] fields;
    Nullable!ulong nominalKey;
}

/// One isolated Luau state with typed access from D. It belongs to the thread that created it. Call
/// `close` before releasing it.
final class VM
{
    private State* state;
    private NativeThread owner;
    private size_t nativeBytes, peakNativeBytes;

    private void chargeNative(size_t bytes)
    {
        require(bytes <= limits.nativeBytes - nativeBytes, Failure.limit, "Native byte limit");
        nativeBytes += bytes;
        if (peakNativeBytes < nativeBytes)
            peakNativeBytes = nativeBytes;
    }

    /// Attribute a host allocation to this VM. Release the reservation when its owner disposes it.
    NativeReservation reserveNative(size_t bytes)
    {
        check();
        chargeNative(bytes);
        scope (failure)
            nativeBytes -= bytes;
        return new NativeReservation(this, bytes);
    }

    private size_t loggedBytes, loggedMessages, droppedMessages;
    private void delegate(string) logSink;
    private void delegate(Exception) nativeErrorSink;

    /// Give the host the original failure. The caller only transports a safe summary.
    package(meykolau) void reportNative(Exception failure) nothrow
    {
        if (!nativeErrorSink)
            return;
        immutable outer = cleaning;
        cleaning = true;
        scope (exit)
            cleaning = outer;
        try
            nativeErrorSink(failure);
        catch (Exception)
        { /* A host observer cannot replace the failure that it observes. */ }
    }

    private Cancellation token;
    private Phase phase_;
    private bool runtimeOwned, inCallback;

    private Limits limits;
    /// Execution limit of the next outermost call.
    private Duration allowance;

    /// Tighten the execution limit until the next change. The default lifts the restriction.
    package(meykolau) void restrictExecution(Duration limit = Duration.max)
    {
        allowance = min(limit, limits.deadline);
    }

    private uint active;
    private uint liveRefs;
    private CallContext frame;
    private struct Conversion
    {
        uint level;
        size_t elements, bytes;
        bool bounded;
        TableAncestor* ancestor;
        uint entries;
        MonoTime end;

        /// A script can choose keys that collide in the associative array under construction, and
        /// each insertion then costs as much as all the entries before it.
        void checkTime(Duration limit)
        {
            immutable now = MonoTime.currTime;
            if (end == MonoTime.init)
                end = now + limit;
            require(now < end, Failure.timeout, "Conversion deadline exceeded");
        }
    }

    private Conversion conversion;
    private struct TableAncestor
    {
        const(void)* identity;
        TableAncestor* previous;
    }

    private Conversion beginBoundary()
    {
        auto saved = conversion;
        conversion = Conversion(0, limits.elements, limits.copyBytes, true, null);
        return saved;
    }

    private void enterConversion()
    {
        require(conversion.level < limits.conversionDepth, Failure.limit, "Conversion depth");
        if (!conversion.level && !conversion.bounded)
            conversion = Conversion(0, limits.elements, limits.copyBytes);
        conversion.level++;
    }

    private void charge(size_t bytes)
    {
        require(conversion.elements && bytes <= conversion.bytes,
                Failure.limit, "Conversion budget");
        conversion.elements--;
        conversion.bytes -= bytes;
    }

    private bool[string] exports;
    private Callback[long] callbacks;
    private long nextCallback;
    package(meykolau) ApiRegistry registry;
    private Table[TypeInfo] metatables;
    private bool[TypeInfo] enumerations;
    private long[void* ] identities;
    private Registration[long] objects;
    private bool[TypeInfo_Class] scriptOwned;
    private Object[ulong][TypeInfo] keyed;
    private BoundShape[string] shapes;
    private long nextId;

    /// Type definitions for the analyzer.
    string definitions()
    {
        check();
        return registry.definitions();
    }

    /// A typed stand-in for one `@native` module.
    string moduleStub(string id)
    {
        check();
        return registry.moduleStub(id);
    }

    /// Hover documentation for luau-lsp, as JSON.
    string editorDocumentation(string identity = "@host")
    {
        check();
        return registry.editorDocumentation(identity);
    }

    /// The registered API as versioned JSON.
    string dumpApi()
    {
        check();
        return registry.json();
    }

    /// The registered API as Markdown.
    string reference()
    {
        check();
        return registry.markdown();
    }

    /// Open a VM with a sandboxed standard library.
    this(VMOptions options = VMOptions.init)
    {
        owner = NativeThread.getThis();
        limits = options.limits;
        registry = ApiRegistry(options.capabilities);
        // The bridge adds nanoseconds to a clock reading.
        require(limits.deadline > Duration.zero && limits.deadline <= int.max.msecs,
                Failure.configuration, "Invalid execution deadline");
        restrictExecution();
        require(compatible(), Failure.configuration, "Incompatible Luau ABI");
        token = new Cancellation;
        state = mx_open(limits.vmBytes, 0);
        require(state !is null, Failure.limit, "VM initialization failed");
        GC.addRoot(cast(void*) token);
        mx_cancellation(state, &token.state, null);
        scope (failure)
            close();
        logSink = options.logSink;
        nativeErrorSink = options.nativeErrorSink;
        auto printer = makeClosure(new PrintCallback(this));
        scope (exit)
            printer.release();
        putGlobal("print", printer);
    }

    /// A token that stops this VM for good, from any thread.
    @property Cancellation cancellation()
    {
        threadCheck();
        return token;
    }

    package(meykolau) void taskCancellation(Cancellation target)
    {
        check();
        mx_cancellation(state, &token.state, target ? &target.state : null);
    }

    package(meykolau) void threadCheck()
    {
        require(owner is NativeThread.getThis(), Failure.invalidReference, "Wrong VM thread");
    }

    package(meykolau) bool cleaning, deciding, decisionViolation, predicate;

    package(meykolau) void effect()
    {
        if (!deciding)
            return;
        decisionViolation = true;
        throw new LuauException(Failure.permission, "Mutation unavailable during decision");
    }

    /// Admit the owner thread to an open VM and collect what Luau released meanwhile.
    package(meykolau) void check()
    {
        threadCheck();
        require(!cleaning, Failure.invalidReference, "VM unavailable during cleanup");
        require(state !is null, Failure.invalidReference, "Closed VM");
        long id;
        size_t serial;
        while (mx_release(state, &id, &serial))
            if (id < 0)
            {
                if (auto cb = id in callbacks)
                {
                    nativeBytes -= (*cb).bodyBytes;
                    GC.removeRoot(cast(void*)*cb);
                    callbacks.remove(id);
                }
            }
            else if (auto entry = id in objects)
                if (entry.wrapper == serial)
                {
                    entry.wrapper = 0;
                    if (!entry.leases)
                        forget(id);
                }
    }

    package(meykolau) size_t sourceByteLimit()
    {
        return limits.sourceBytes;
    }

    /// Current counters.
    @property VMStats stats()
    {
        check();
        VMStats result;
        result.currentBytes = mx_current(state);
        result.peakBytes = mx_peak(state);
        result.growthAttempts = mx_attempts(state);
        result.references = liveRefs;
        result.objects = objects.length;
        result.callbacks = callbacks.length;
        result.nativeBytes = nativeBytes;
        result.peakNativeBytes = peakNativeBytes;
        result.logBytes = loggedBytes;
        result.logMessages = loggedMessages;
        result.logDropped = droppedMessages;
        return result;
    }

    /// Current phase.
    @property Phase phase()
    {
        threadCheck();
        return phase_;
    }

    /// Live D handles.
    @property uint referenceCount()
    {
        threadCheck();
        return liveRefs;
    }

    /// Destroy the state and expire every handle. Later calls do nothing.
    void close()
    {
        threadCheck();
        if (!state)
            return;
        require(!active, Failure.configuration, "Cannot close active VM");
        require(!runtimeOwned, Failure.configuration, "Runtime owns this VM");
        phase_ = Phase.closing;
        token.retire();
        mx_close(state);
        GC.removeRoot(cast(void*) token);
        state = null;
        foreach (cb; callbacks)
            GC.removeRoot(cast(void*) cb);
        callbacks = null;
        logSink = null;
        nativeErrorSink = null;
        foreach (ref entry; objects)
        {
            if (entry.owner)
                entry.owner.ids = null;
            foreach (roots; entry.fields)
                roots.close();
        }
        objects = null;
        nativeBytes = 0;
        identities = null;
        keyed = null;
        shapes = null;
        metatables = null;
        liveRefs = 0;
        phase_ = Phase.closed;
    }

    private void config(string name)
    {
        check();
        require(phase_ == Phase.configuring, Failure.configuration, "VM already sealed");
        identifier(name);
        require(name !in exports, Failure.configuration, "Duplicate export");
        auto op = Operation(code: OpCode.getGlobal, name: name.toStringz);
        run(op);
        scope (exit)
            pop();
        require(lua_type(state, -1) == Tag.nil, Failure.configuration, "Reserved global");
    }

    /// End registration. The first load does it implicitly.
    void seal()
    {
        check();
        if (phase_ == Phase.running)
            return;
        try
        {
            registry.validate();
            run(OpCode.seal);
        }
        catch (LuauException ex)
        {
            shutdown();
            throw ex;
        }
        phase_ = Phase.running;
    }

    private void run(ref Operation op, int args = 0)
    {
        if (auto status = mx_op(state, &op, args))
            throw nativeFailure(state, status);
    }

    private void run(OpCode code, int args = 0)
    {
        auto op = Operation(code: code);
        run(op, args);
    }

    private void pop()
    {
        lua_settop(state, lua_gettop(state) - 1);
    }

    /// Convert the value on top of the stack and remove it.
    private T take(T)()
    {
        scope (exit)
            pop();
        return read!T(-1);
    }

    /// One access of the host. It has a conversion budget of its own and leaves no stack behind.
    private struct Access
    {
        private VM vm;
        private int base;
        private Conversion outer;

        @disable this(this);

        ~this()
        {
            lua_settop(vm.state, base);
            vm.conversion = outer;
        }
    }

    private Access access()
    {
        return Access(this, lua_gettop(state), beginBoundary());
    }

    version (MeykolauTests) package(meykolau) void failGrowth(size_t ordinal)
    {
        mx_fail(state, ordinal);
    }

    private void reserve(int slots = 1)
    {
        require(lua_checkstack(state, slots) != 0, Failure.limit, "VM stack limit");
    }

    /// Push the first entry at or after the position `at` and return the position that follows
    /// it, or push nothing and return -1. The table must not change meanwhile.
    private int nextEntry(int table, int at)
    {
        if (++conversion.entries % 256 == 0)
            conversion.checkTime(allowance);
        reserve(2);
        return lua_rawiter(state, table, at);
    }

    /// Publish a D function, with its `@Expose` overloads, as a global. The name comes from the
    /// declaration, or from its `@ScriptName`.
    void registerFunction(alias fn)(string name = publicName!(FreeFunctions!fn[0]))
    {
        config(name);
        alias group = FreeFunctions!fn;
        if (!permits(requiredCapability!(group[0])))
            return;
        static if (group.length == 1)
            auto callback = binding!(group[0])();
        else
            auto callback = makeClosure(new OverloadGroup!(void, "", group)(this));
        scope (exit)
            callback.release();
        registry.registerFunction!fn(name);
        scope (failure)
            shutdown();
        putGlobal(name, callback);
    }

    /// Manual adapters use scoped arguments and the same protected result channel as generated bindings.
    void registerManual(Declaration contract, void delegate(CallContext) handler)
    {
        config(contract.name);
        require(contract.callable && handler !is null, Failure.configuration,
                "Expected callable manual binding");
        if (!permits(contract.capability))
            return;
        auto callback = new ManualCallback(this, contract.snapshot(), handler);
        auto fn = makeClosure(callback);
        scope (exit)
            fn.release();
        registry.registerManual(contract);
        scope (failure)
            shutdown();
        putGlobal(contract.name, fn);
    }

    /// Create an owner for several handles.
    ReferenceScope referenceScope()
    {
        check();
        return new ReferenceScope(this);
    }

    /// Publish a delegate as a global. Pass `query` if it has no effect. See `Query`.
    void registerDelegate(D)(string name, D handler, bool query = false)
            if (isDelegate!D)
    {
        config(name);
        auto f = bind(handler, query);
        scope (exit)
            f.release();
        Declaration d;
        d.name = name;
        d.query = query;
        d.type = apiType!(ReturnType!D)();
        d.kind = MemberKind.function_;
        static foreach (i, T; Parameters!D)
        {
            {
                import std.conv : to;

                d.parameters ~= Parameter("arg" ~ to!string(i + 1), apiType!(T, false)(), false);
            }
        }
        registry.add(d);
        scope (failure)
            shutdown();
        putGlobal(name, f);
    }

    package(meykolau) void retireThread(Table threads, Function driver)
    {
        auto base = lua_gettop(state);
        scope (exit)
            lua_settop(state, base);
        push(threads);
        push(driver);
        run(OpCode.retireThread, 2);
    }

    package(meykolau) Function taskErrorHandler()
    {
        run(OpCode.threadError);
        return take!Function();
    }

    package(meykolau) void claim()
    {
        check();
        runtimeOwned = true;
    }

    package(meykolau) bool idle()
    {
        threadCheck();
        return !active;
    }

    package(meykolau) void requireIdle()
    {
        threadCheck();
        require(!active && !cleaning, Failure.configuration, "Native call in progress");
    }

    package(meykolau) void shutdown()
    {
        requireIdle();
        runtimeOwned = false;
        close();
    }

    package(meykolau) string caller()
    {
        check();
        auto p = mx_caller(state);
        require(p !is null, Failure.runtime, "No script module caller");
        return fromStringz(p).idup;
    }

    package(meykolau) bool permits(string capability) const
    {
        return registry.permits(capability);
    }

    package(meykolau) void install(T)(string name, T value)
    {
        config(name);
        putGlobal(name, value);
    }

    /// Turn a delegate into a Luau function without publishing it.
    Function bind(D)(D dg, bool query = false) if (isDelegate!D)
    {
        check();
        require(dg !is null, Failure.argument, "Expected callable delegate");
        auto cb = new TypedCallback!(D, void, "", D)(this);
        cb.handler = dg;
        cb.query = query;
        return makeClosure(cb);
    }

    package(meykolau) Function binding(alias fn)()
    {
        require(permits(requiredCapability!fn), Failure.configuration, "Missing capability");
        return makeClosure(new TypedCallback!fn(this));
    }

    private Function makeClosure(Callback callback)
    {
        auto token = cast(void*) callback;
        GC.setAttr(token, GC.BlkAttr.NO_MOVE);
        require(callbacks.length < limits.callbacks, Failure.limit, "Callback limit");
        auto id = -identity(nextCallback);
        auto bytes = callback.bodyBytes;
        chargeNative(bytes);
        scope (failure)
            nativeBytes -= bytes;
        callbacks[id] = callback;
        GC.addRoot(token);
        scope (failure)
        {
            GC.removeRoot(token);
            callbacks.remove(id);
        }
        auto op = Operation(code: OpCode.closure, context: token, entry: &dispatchCallback, id: id);
        run(op);
        return take!Function();
    }

    /// Register several types in order.
    void register(Types...)() if (Types.length > 1)
    {
        check();
        require(phase_ == Phase.configuring, Failure.configuration, "VM already sealed");
        scope (failure)
            shutdown();
        static foreach (T; Types)
            register!T();
    }

    /// Register an enum. Its members cross the boundary as strings.
    void register(T)() if (is(T == enum))
    {
        check();
        require(phase_ == Phase.configuring, Failure.configuration, "VM already sealed");
        if (!registry.permitsType!T())
            return;
        registry.register!T();
        enumerations[typeid(T)] = true;
    }

    /// Register a `@ScriptClass` or `@ScriptValue`. Bases come first.
    void register(T)() if (!is(T == enum))
    {
        check();
        require(phase_ == Phase.configuring, Failure.configuration, "VM already sealed");
        static if (hasUDA!(T, ScriptValue))
        {
            static assert(is(T == struct) && __traits(isPOD, T) && safeValue!T,
                    "ScriptValue requires plain scalar storage");
            enum ownership = Ownership.value;
        }
        else
            enum ownership = getUDAs!(T, ScriptClass)[0].ownership;
        if (!registry.permitsType!T())
            return;
        identifier(publicName!T);
        require(typeid(T) !in metatables, Failure.configuration, "Duplicate class");
        scope (failure)
            shutdown();
        auto meta = newTable();
        auto index = new Accessor!(T, false)(this);
        auto setter = new Accessor!(T, true)(this);
        static foreach (name; __traits(allMembers, T))
        {
            static if (!is(MemberOwner!(T, name) == void))
            {
                {
                    alias original = MemberOwner!(T, name);
                    alias member = Member!(original, name);
                    enum publicKey = publicName!member;
                    identifier(publicKey);
                    static if (!isSomeFunction!member && hasUDA!(typeof(member), EventBinding))
                    {
                        require(runtimeOwned, Failure.configuration,
                                "Signal binding requires Runtime");
                        registry.events = true;
                    }
                    require(publicKey.length < 2 || publicKey[0 .. 2] != "__",
                            Failure.configuration, "Reserved member name");
                    static if (isSomeFunction!member && !__traits(isStaticFunction, member)
                            && !(functionAttributes!member & FunctionAttribute.property))
                        if (permits(requiredCapability!member))
                            {
                            static if (Methods!(original, name).length == 1)
                                index.methods[publicKey] = makeClosure(new TypedCallback!(member,
                                        original, name)(this));
                            else
                                index.methods[publicKey] = makeClosure(new OverloadGroup!(original,
                                        name, Methods!(original, name))(this));
                        }
                }
            }
        }
        auto getter = makeClosure(index);
        scope (exit)
            getter.release();
        auto writer = makeClosure(setter);
        scope (exit)
            writer.release();
        meta.set("__index", getter);
        meta.set("__newindex", writer);
        meta.set("__metatable", "protected");
        metatables[typeid(T)] = meta;
        static if (is(T == class))
            scriptOwned[typeid(T)] = ownership == Ownership.scriptOwned;
        registry.register!T();
    }

    /// Publish the constructors and static functions of a registered type, or the members of an
    /// enum, as a global table.
    void exportType(T)(string name = publicName!T)
    {
        config(name);
        if (!registry.permitsType!T())
            return;
        auto ns = namespaceTable!T();
        scope (exit)
            ns.release();
        registry.exportType!T(name);
        scope (failure)
            shutdown();
        putGlobal(name, ns);
    }

    private Table namespaceTable(T)()
    {
        auto ns = newTable();
        scope (failure)
            ns.release();
        static if (is(T == enum))
        {
            static foreach (i, value; EnumMembers!T)
                ns.set(__traits(allMembers, T)[i], value);
        }
        else
            static foreach (key; __traits(derivedMembers, T))
        {
            {
                alias group = ExportGroup!(T, key);
                static if (group.length)
                {
                    if (permits(requiredCapability!(group[0])))
                    {
                        static if (group.length > 1)
                            auto f = makeClosure(new OverloadGroup!(T, "", group)(this));
                        else static if (key == "__ctor")
                            auto f = makeClosure(new TypedCallback!(group[0],
                                    void, "", void, T)(this));
                        else
                            auto f = binding!(group[0])();
                        scope (exit)
                            f.release();
                        ns.set(exportName!(group[0]), f);
                    }
                }
            }
        }
        ns.freeze();
        return ns;
    }

    /// Define an arithmetic or comparison metamethod of a `@ScriptValue`.
    void registerOperator(T, alias fn)(string name)
    {
        check();
        require(phase_ == Phase.configuring, Failure.configuration, "VM already sealed");
        if (!permits(requiredCapability!fn))
            return;
        registry.registerOperator!(T, fn)(name);
        scope (failure)
            shutdown();
        auto f = binding!fn();
        scope (exit)
            f.release();
        metatables[typeid(T)].set(name, f);
    }

    /// Revoke a published object. Every wrapper that scripts still hold becomes invalid.
    void invalidate(T)(T object) if (is(T == class))
    {
        check();
        if (auto id = cast(void*) object in identities)
            forget(*id);
    }

    private void forget(long id)
    {
        auto entry = id in objects;
        if (!entry)
            return;
        auto retired = *entry;
        objects.remove(id);
        identities.remove(cast(void*) retired.instance);
        nativeBytes -= typeid(retired.instance).initializer.length;
        if (!retired.nominalKey.isNull)
            keyed[typeid(retired.instance)].remove(retired.nominalKey.get);
        if (retired.owner)
            retired.owner.ids.remove(id);
        foreach (roots; retired.fields)
            roots.close();
    }

    /// Keep an exported script-owned object alive independently of its userdata.
    ObjectLease lease(T)(T value) if (is(T == class))
    {
        check();
        auto id = cast(void*) value in identities;
        require(id !is null && scriptOwned[typeid(value)],
                Failure.invalidReference, "Expected live script-owned object");
        auto retention = new ObjectLease(this, *id);
        auto entry = *id in objects;
        require(entry.leases < uint.max, Failure.limit, "Lease limit");
        ++entry.leases;
        return retention;
    }

    /// Run a full Luau garbage collection.
    void collect()
    {
        check();
        run(OpCode.collect);
        check();
    }

    private long attach(Object value)
    {
        require(objects.length < limits.objects, Failure.limit, "Native object limit");
        auto id = identity(nextId);
        auto key = cast(void*) value;
        GC.setAttr(key, GC.BlkAttr.NO_MOVE);
        auto bytes = typeid(value).initializer.length;
        chargeNative(bytes);
        scope (failure)
            nativeBytes -= bytes;
        objects[id] = Registration(value);
        scope (failure)
            objects.remove(id);
        identities[key] = id;
        return id;
    }

    /// Create an owner for host objects.
    ObjectScope objectScope()
    {
        check();
        return new ObjectScope(this);
    }

    /// Look up an existing registration without rooting its weak userdata.
    T registered(T)(ulong key) if (is(T : NominalObject))
    {
        check();
        return cast(T) keyed.get(typeid(T), null).get(key, null);
    }

    /// Live registrations of one nominal class.
    size_t registeredCount(T)() if (is(T : NominalObject))
    {
        check();
        return keyed.get(typeid(T), null).length;
    }

    /// Snapshot the sparse host registrations. This creates no Luau retention.
    T[] registeredValues(T)() if (is(T : NominalObject))
    {
        check();
        auto index = keyed.get(typeid(T), null);
        T[] snapshot = new T[index.length];
        size_t i;
        foreach (value; index.byValue)
            snapshot[i++] = cast(T) value;
        return snapshot;
    }

    /// Revoke every live object of one nominal class.
    void invalidateRegistered(T)() if (is(T : NominalObject))
    {
        check();
        foreach (obj; keyed.get(typeid(T), null).values)
            invalidate(obj);
    }

    /// Publish hand-written functions as a global table.
    void registerNamespace(string name, ManualBinding[] bindings)
    {
        config(name);
        Declaration[] members;
        auto ns = manualTable(bindings, members);
        scope (exit)
            ns.release();
        registry.namespace(name, members);
        scope (failure)
            shutdown();
        putGlobal(name, ns);
    }

    package(meykolau) Table manualTable(ManualBinding[] bindings, ref Declaration[] members)
    {
        auto ns = newTable();
        scope (failure)
            ns.release();
        foreach (b; bindings)
        {
            auto decl = b.declaration.snapshot();
            identifier(decl.name);
            validateManual(decl);
            require(decl.callable && b.invoke && !ns.contains(decl.name),
                    Failure.configuration, "Invalid namespace member");
            if (!permits(decl.capability))
                continue;
            auto fn = makeClosure(new ManualCallback(this, decl, b.invoke));
            scope (exit)
                fn.release();
            ns.set(decl.name, fn);
            members ~= decl;
        }
        ns.freeze();
        return ns;
    }

    /// Define additional nominal members over one already registered script-owned representation.
    /// Register parents before children. Property adapters receive (receiver, key [, value]).
    void registerShape(T)(string name, string base, ManualBinding[] bindings)
            if (is(T : NominalObject))
    {
        check();
        identifier(name);
        require(phase_ == Phase.configuring && typeid(T) in metatables && scriptOwned[typeid(T)]
                && name !in shapes, Failure.configuration, "Invalid shape registration");
        bool root = name == publicName!T;
        require(root ? !base.length : base in shapes && shapes[base].representation == typeid(T),
                Failure.configuration, "Invalid nominal base");
        BoundShape shape;
        shape.representation = typeid(T);
        shape.base = base;
        if (!root)
        {
            shape.members = shapes[base].members.dup;
            shape.declared = shapes[base].declared.dup;
        }
        ClassSchema schema;
        schema.name = name;
        schema.base = base;
        schema.ownership = Ownership.scriptOwned;
        scope (failure)
            shutdown();
        auto reflectedMembers = describeClass!T().members;
        foreach (ref member; bindings)
        {
            auto d = member.declaration.snapshot();
            identifier(d.name);
            require(d.name.length < 2 || d.name[0 .. 2] != "__",
                    Failure.configuration, "Reserved member");
            foreach (ref reflected; reflectedMembers)
                require(d.name != reflected.name, Failure.configuration,
                        "Native member collision");
            require(d.name !in shape.declared && member.invoke
                    && d.writable == (member.write !is null),
                    Failure.configuration, "Invalid shape member");
            shape.declared[d.name] = true;
            if (d.callable)
                validateManual(d);
            if (!permits(d.capability))
                continue;
            auto b = BoundMember(ManualBinding(d, member.invoke, member.write));
            d.declaredBy = name;
            if (d.callable)
            {
                d.kind = MemberKind.method;
                auto fn = new ManualCallback(this, d, member.invoke);
                fn.receiver = (CallContext frame) {
                    auto obj = frame.argument(0).read!T;
                    require(matchesShape!T(obj, name),
                            Failure.invalidReference, "Invalid nominal receiver");
                };
                if (member.finish)
                {
                    require(!d.overloads.length, Failure.configuration,
                            "Delegated method must have one signature");
                    fn.contract.type = ApiType(TypeKind.primitive, "function");
                    auto resolve = makeClosure(fn);
                    scope (exit)
                        resolve.release();
                    auto returned = d;
                    returned.parameters = null;
                    if (d.type.kind == TypeKind.pack)
                        foreach (part; d.type.children)
                            returned.parameters ~= Parameter("result", part);
                    else
                        returned.parameters ~= Parameter("result", d.type);
                    auto output = new ManualCallback(this, returned, member.finish);
                    output.receiver = fn.receiver;
                    auto finish = makeClosure(output);
                    scope (exit)
                        finish.release();
                    if (methodFactory == Function.init)
                        methodFactory = loadChunk(compile(q{
                            local resolve, finish = ...
                            return function(self, ...)
                                local entry = resolve(self, ...)
                                return finish(self, entry(self, ...))
                            end
                        }, "@host/method"));
                    b.method = methodFactory.call!Function(resolve, finish);
                }
                else
                    b.method = makeClosure(fn);
            }
            schema.members ~= d;
            shape.members[d.name] = b;
        }
        if (root)
            registry.extendClass(name, schema.members);
        else
            registry.add(schema);
        shapes[name] = shape;
    }

    private Function methodFactory;

    private bool matchesShape(T)(T value, string target)
    {
        if (value.bindingVM !is this)
            return false;
        auto name = value.bindingType;
        while (name.length)
        {
            auto s = name in shapes;
            if (!s || s.representation != typeid(cast(Object) value))
                break;
            if (name == target)
                return true;
            name = s.base;
        }
        return false;
    }
    // Nominal results can be verified from the same registered representation used by dispatch.
    // Structural table contents and function behavior remain the manual adapter's contract.
    private void checkNominalResult(ref ApiType type, int index)
    {
        if (type.kind == TypeKind.optional && lua_type(state, index) != Tag.nil)
            checkNominalResult(type.children[0], index);
        if (type.kind != TypeKind.named || type.name !in shapes)
            return;
        auto registered = mx_object(state, index) in objects;
        auto instance = registered ? cast(NominalObject) registered.instance : null;
        require(instance && matchesShape(instance, type.name), Failure.argument,
                "Invalid nominal result");
    }

    /// Publish a nominal object as a global.
    void setNominalGlobal(T)(string name, T value) if (is(T : NominalObject))
    {
        config(name);
        require(value && matchesShape(value, value.bindingType),
                Failure.configuration, "Unknown nominal value");
        registry.add(Declaration(name, ApiType.named(value.bindingType)));
        scope (failure)
            shutdown();
        putGlobal(name, value);
    }

    private void pushObject(T)(T value)
    {
        require(value !is null, Failure.argument, "Expected native object");
        auto meta = typeid(value) in metatables;
        require(meta !is null, Failure.configuration, "Unregistered dynamic class");
        NominalObject nominal;
        static if (is(T : NominalObject))
            nominal = value;
        else if (shapes.length)
            nominal = cast(NominalObject) value;
        if (nominal)
        {
            require(nominal.bindingVM is this, Failure.invalidReference, "Foreign nominal object");
            auto shape = nominal.bindingType in shapes;
            require(shape && shape.representation == typeid(value),
                    Failure.invalidReference, "Unregistered nominal shape");
            auto existing = keyed.get(typeid(value), null).get(nominal.bindingKey, null);
            if (existing && existing !is value)
            {
                auto previous = cast(NominalObject) existing;
                require(previous.bindingType == nominal.bindingType,
                        Failure.invalidReference, "Conflicting nominal key");
                value = cast(T) existing;
            }
        }
        auto key = cast(void*) value;
        long id;
        bool created;
        if (auto existing = key in identities)
            id = *existing;
        else
        {
            require(!inCallback || scriptOwned[typeid(value)], Failure.configuration,
                    "Host factory must adopt the object into an ObjectScope");
            id = attach(value);
            if (nominal)
            {
                keyed[typeid(value)][nominal.bindingKey] = value;
                objects[id].nominalKey = nominal.bindingKey;
            }
            created = true;
        }
        scope (failure)
            if (created)
                invalidate(value);
        push(*meta);
        auto owned = scriptOwned[typeid(value)];
        auto op = Operation(code: owned ? OpCode.scriptObject : OpCode.hostObject, id: id);
        run(op, 1);
        if (owned)
            objects[id].wrapper = op.size;
    }

    /// Publish a value as a read-only global. Containers are copied and frozen.
    void setGlobal(T)(string name, T value)
    {
        config(name);
        static assert(!is(T == Ref!k, int k),
                "Mutable references cannot be global configuration data");
        registry.global!T(name);
        scope (failure)
            shutdown();
        putGlobal!true(name, value);
    }

    private void putGlobal(bool frozen = false, T)(string name, T value)
    {
        auto base = lua_gettop(state);
        scope (exit)
            lua_settop(state, base);
        marshal!frozen(value);
        auto op = Operation(code: OpCode.setGlobal, name: name.toStringz);
        exports[name] = true;
        scope (failure)
            exports.remove(name);
        run(op, 1);
    }

    /// Read a global of the shared environment. Scripts write to their own.
    T getGlobal(T)(string name)
    {
        check();
        identifier(name);
        auto op = Operation(code: OpCode.getGlobal, name: name.toStringz);
        run(op);
        return take!T();
    }

    /// Instantiate a chunk in an environment of its own.
    Function load(Chunk chunk)
    {
        check();
        require(chunk !is null, Failure.argument, "Expected compiled chunk");
        seal();
        return loadChunk(chunk);
    }

    package(meykolau) Function loadChunk(Chunk chunk)
    {
        auto control = newControl();
        auto op = Operation(code: OpCode.load, name: chunk.sourceName.toStringz);
        op.data = chunk.bytes.ptr;
        op.size = chunk.bytes.length;
        op.id = allowance.total!"nsecs";
        run(op);
        control.slot = op.slot;
        control.source = chunk.sourceName;
        liveRefs++;
        return Function(control);
    }

    /// Compile, load and call once.
    T execute(T = void)(string source, string sourceName,
            CompileOptions options = CompileOptions.init)
    {
        check();
        options.maxSourceBytes = min(options.maxSourceBytes, limits.sourceBytes);
        auto fn = load(compile(source, sourceName, options));
        scope (exit)
            fn.release();
        return fn.call!T();
    }

    private Control newControl()
    {
        require(liveRefs < limits.references, Failure.limit, "Reference limit");
        return new Control(this);
    }

    private Control retainAt(int index)
    {
        auto control = newControl();
        reserve();
        lua_pushvalue(state, index);
        auto op = Operation(code: OpCode.retain);
        run(op, 1);
        control.slot = op.slot;
        liveRefs++;
        return control;
    }

    /// Return an independently owned reference to the registered immutable copy.
    OpaqueUserdata copyValue(T)(T value)
            if (hasUDA!(T, ScriptValue) || is(T : NominalObject))
    {
        check();
        push(value);
        return take!OpaqueUserdata();
    }

    /// Create a table. With weak keys, an entry disappears with its key.
    Table newTable(bool weakKeys = false)
    {
        check();
        run(weakKeys ? OpCode.weakKeys : OpCode.newTable);
        return take!Table();
    }

    /// Create a zeroed buffer.
    Buffer newBuffer(size_t length)
    {
        check();
        require(length <= limits.copyBytes, Failure.limit, "Buffer size limit");
        auto op = Operation(code: OpCode.newBuffer, size: length);
        run(op);
        return take!Buffer();
    }

    // Consume only explicit callback-result transfers. All tuple slots are rooted
    // before any release, including when the same retention occurs more than once.
    private int publish(T)(T result)
    {
        static if (is(T == Transferred!U, U))
        {
            scope (exit)
                visitControls(result.value, (Control c) {
                    if (c && c.owner is this && !c.scopeOwner)
                        c.drop();
                });
            visitControls(result.value, (Control c) {
                require(c && c.owner is this && c.slot > 0 && !c.scopeOwner,
                    Failure.invalidReference, "Invalid or scope-owned transfer");
            });
            return publish(result.value);
        }
        else static if (isTuple!T)
        {
            foreach (ref item; result.expand)
                push(item);
            return cast(int) T.length;
        }
        else
        {
            push(result);
            return 1;
        }
    }

    private void push(T)(T value)
    {
        marshal!false(value);
    }

    private void marshal(bool frozen, bool record = false, T)(T value)
    {
        enterConversion();
        scope (exit)
            conversion.level--;
        charge(0);
        reserve();
        static if (is(T == Value))
            value.match!((v) {
                static if (is(typeof(v) == typeof(null)))
                    lua_pushnil(state);
                else
                    marshal!(frozen, record)(v);
            });
        else static if (is(T == enum))
        {
            require((typeid(T) in enumerations) !is null,
                    Failure.configuration, "Unregistered enum");
            foreach (i, member; EnumMembers!T)
                if (value == member)
                {
                    marshal!(frozen, record)(__traits(allMembers, T)[i]);
                    return;
                }
            throw new LuauException(Failure.argument, "Unknown enum value");
        }
        else static if (is(T == bool))
            lua_pushboolean(state, value);
        else static if ((isIntegral!T && !isSomeChar!T) || is(T == float) || is(T == double))
        {
            number!T(cast(double) value);
            lua_pushnumber(state, cast(double) value);
        }
        else static if (is(T == string) || is(T == ByteString))
        {
            static if (is(T == string))
                auto data = value;
            else
                auto data = cast(string) value.bytes;
            charge(data.length);
            static if (is(T == string))
                checkText(data);
            auto op = Operation(code: OpCode.pushString, data: data.ptr, size: data.length);
            run(op);
        }
        else static if (isDelegate!T)
        {
            auto fn = bind(value);
            scope (exit)
                fn.release();
            push(fn);
        }
        else static if (hasUDA!(T, EventBinding))
        {
            require(runtimeOwned && value !is null, Failure.configuration,
                    "Invalid signal observer");
            auto observer = value.observer();
            scope (exit)
                observer.release();
            push(observer);
        }
        else static if (hasUDA!(T, ScriptCodec))
        {
            alias Adapter = getUDAs!(T, ScriptCodec)[0].codec;
            static assert(codecWire!(Adapter.Wire), "Codec wire must contain only copied data");
            Adapter.Wire wire = Adapter.encode(value);
            marshal!(frozen, record)(wire);
        }
        else static if (hasUDA!(T, ScriptValue))
        {
            static assert(safeValue!T && __traits(isPOD, T), "Unsafe ScriptValue");
            auto meta = typeid(T) in metatables;
            require(meta !is null, Failure.configuration, "Unregistered value");
            push(*meta);
            auto op = Operation(code: OpCode.copyValue, slot: meta.control.slot);
            op.data = cast(const(char)*)&value;
            op.size = T.sizeof;
            run(op, 1);
        }
        else static if (is(T == class) && hasUDA!(T, ScriptClass))
            pushObject(value);
        else static if (is(T == Vector))
            lua_pushvector(state, number!float(value.x),
                    number!float(value.y), number!float(value.z));
        else static if (is(T == Ref!k, int k))
        {
            static assert(!frozen, "Mutable references cannot be global configuration data");
            require(value.vm is this, Failure.invalidReference, "Foreign VM reference");
            mx_getref(state, value.control.slot);
        }
        else static if (is(T == Nullable!U, U))
        {
            if (value.isNull)
                lua_pushnil(state);
            else
                marshal!(frozen, record)(value.get);
        }
        else static if (hasUDA!(T, ScriptRecord))
        {
            auto base = lua_gettop(state);
            scope (failure)
                lua_settop(state, base);
            charge(T.sizeof);
            run(OpCode.newTable);
            static foreach (i, name; FieldNameTuple!T)
            {
                {
                    reserve();
                    lua_pushvalue(state, base + 1);
                    marshal!(frozen, true)(name);
                    marshal!(frozen, true)(value.tupleof[i]);
                    run(OpCode.rawSet, 3);
                }
            }
            reserve();
            lua_pushvalue(state, base + 1);
            run(OpCode.freeze, 1);
        }
        else static if (isArray!T || isAssociativeArray!T)
        {
            static if (isAssociativeArray!T)
                alias E = ValueType!T;
            else
                alias E = typeof(value[0]);
            static assert((record || !is(E == Nullable!U, U)) && !is(E == Value),
                    "Nil-bearing values cannot be by-copy table entries");
            static if (isAssociativeArray!T)
                enum stride = KeyType!T.sizeof + E.sizeof;
            else
                enum stride = E.sizeof;
            require(value.length <= conversion.bytes / stride
                    && value.length <= conversion.elements, Failure.limit, "Table copy budget");
            conversion.bytes -= value.length * stride;
            auto base = lua_gettop(state);
            scope (failure)
                lua_settop(state, base);
            run(OpCode.newTable);
            foreach (key, ref item; value)
            {
                reserve();
                lua_pushvalue(state, base + 1);
                static if (isAssociativeArray!T)
                {
                    alias K = KeyType!T;
                    static assert(is(K == string) || is(K == bool)
                            || isIntegral!K || is(K == enum), "Unsupported map key");
                    marshal!(frozen, record)(key);
                }
                else
                    marshal!(frozen, record)(key + 1);
                marshal!(frozen, record)(item);
                run(OpCode.rawSet, 3);
            }
            static if (frozen || record)
            {
                reserve();
                lua_pushvalue(state, base + 1);
                run(OpCode.freeze, 1);
            }
        }
        else
            static assert(false, "Unsupported Luau output: " ~ T.stringof);
    }

    private T read(T)(int index)
    {
        enterConversion();
        scope (exit)
            conversion.level--;
        charge(0);
        auto tag = lua_type(state, index);
        static if (is(T == Value))
        {
            switch (tag)
            {
            case Tag.nil:
                return Value(null);
            case Tag.boolean:
                return Value(read!bool(index));
            case Tag.number:
                return Value(read!double(index));
            case Tag.vector:
                return Value(read!Vector(index));
            case Tag.string:
                return Value(read!ByteString(index));
            case Tag.table:
                return Value(read!Table(index));
            case Tag.function_:
                return Value(read!Function(index));
            case Tag.userdata:
                return Value(read!OpaqueUserdata(index));
            case Tag.thread:
                return Value(read!Thread(index));
            case Tag.buffer:
                return Value(read!Buffer(index));
            default:
                throw new LuauException(Failure.argument, "Unsupported dynamic value");
            }
        }
        else static if (is(T == enum))
        {
            require((typeid(T) in enumerations) !is null,
                    Failure.configuration, "Unregistered enum");
            auto name = read!string(index);
            static foreach (i, member; EnumMembers!T)
            {
                static foreach (previous; EnumMembers!T[0 .. i])
                    static assert(member != previous, "Enum aliases need an explicit codec");
                if (name == __traits(allMembers, T)[i])
                    return member;
            }
            throw new LuauException(Failure.argument, "Unknown enum member");
        }
        else static if (is(T == bool))
        {
            require(tag == Tag.boolean, Failure.argument, "Expected boolean");
            return lua_toboolean(state, index) != 0;
        }
        else static if ((isIntegral!T && !isSomeChar!T) || is(T == float) || is(T == double))
        {
            require(tag == Tag.number, Failure.argument, "Expected number");
            return number!T(lua_tonumberx(state, index, null));
        }
        else static if (is(T == string) || is(T == ByteString))
        {
            require(tag == Tag.string, Failure.argument, "Expected string");
            size_t length;
            auto ptr = lua_tolstring(state, index, &length);
            charge(length);
            auto data = ptr[0 .. length].idup;
            static if (is(T == string))
            {
                checkText(data);
                return data;
            }
            else
                return ByteString(cast(immutable(ubyte)[]) data);
        }
        else static if (hasUDA!(T, ScriptCodec))
        {
            alias Adapter = getUDAs!(T, ScriptCodec)[0].codec;
            static assert(codecWire!(Adapter.Wire), "Codec wire must contain only copied data");
            auto wire = read!(Adapter.Wire)(index);
            scope (exit)
                releaseConverted(wire);
            return Adapter.decode(wire);
        }
        else static if (hasUDA!(T, ScriptValue))
        {
            static assert(safeValue!T && __traits(isPOD, T), "Unsafe ScriptValue");
            auto meta = typeid(T) in metatables;
            T value;
            require(meta !is null && mx_copyvalue(state, index,
                    meta.control.slot, &value, T.sizeof) != 0,
                    Failure.argument, "Incorrect copied value type");
            return value;
        }
        else static if (is(T == class) && hasUDA!(T, ScriptClass))
        {
            auto entry = mx_object(state, index) in objects;
            require(entry !is null, Failure.invalidReference, "Invalid native object");
            auto actual = cast(T) entry.instance;
            require(actual !is null, Failure.argument, "Incorrect native class");
            return actual;
        }
        else static if (is(T == Vector))
        {
            require(tag == Tag.vector, Failure.argument, "Expected vector");
            auto p = lua_tovector(state, index);
            return Vector(number!float(p[0]), number!float(p[1]), number!float(p[2]));
        }
        else static if (is(T == Ref!k, int k))
        {
            require(tag == k, Failure.argument, "Unexpected reference type");
            return T(retainAt(index));
        }
        else static if (is(T == Nullable!U, U))
        {
            T value;
            if (tag > Tag.nil)
                value = read!U(index);
            return value;
        }
        else static if (isArray!T || isAssociativeArray!T || hasUDA!(T, ScriptRecord))
        {
            require(tag == Tag.table, Failure.argument, "Expected table");
            auto base = lua_gettop(state);
            auto absolute = index > 0 ? index : base + index + 1;
            // Rooted VM object identity survives stack growth. This D-stack
            // node lives only through the synchronous conversion and its children.
            TableAncestor ancestor = {
                lua_topointer(state, absolute), conversion.ancestor
            };
            for (auto a = conversion.ancestor; a; a = a.previous)
                require(a.identity != ancestor.identity, Failure.argument, "Cyclic by-copy table");
            conversion.ancestor = &ancestor;
            scope (exit)
                conversion.ancestor = ancestor.previous;
            scope (exit)
                lua_settop(state, base);
            static if (hasUDA!(T, ScriptRecord))
            {
                T result;
                bool[Fields!T.length] present;
                charge(T.sizeof);
            }
            else
            {
                static if (isAssociativeArray!T)
                    alias E = ValueType!T;
                else
                    alias E = typeof(T.init[0]);
                static assert(!is(E == Nullable!U, U) && !is(E == Value),
                        "Nil-bearing values cannot be by-copy table entries");
                static if (isAssociativeArray!T)
                    T result;
                else
                {
                    auto n = lua_objlen(state, absolute);
                    require(n <= conversion.elements
                            && n <= conversion.bytes / E.sizeof, Failure.limit, "Array limit");
                    static if (isStaticArray!T)
                        require(n == T.length, Failure.argument, "Array length mismatch");
                    static if (isStaticArray!T)
                        T result;
                    else
                        auto result = new E[n];
                    conversion.bytes -= n * E.sizeof;
                }
            }
            scope (failure)
                releaseConverted(result);
            size_t seen;
            for (int at = nextEntry(absolute, 0); at >= 0; at = nextEntry(absolute, at))
            {
                static if (hasUDA!(T, ScriptRecord))
                {
                    auto key = read!string(-2);
                    bool matched;
                    static foreach (i, name; FieldNameTuple!T)
                        if (key == name)
                            {
                            result.tupleof[i] = read!(Fields!T[i])(-1);
                            present[i] = matched = true;
                        }
                    require(matched, Failure.argument, "Unknown record field");
                }
                else static if (isAssociativeArray!T)
                {
                    alias K = KeyType!T;
                    static assert(is(K == string) || is(K == bool)
                            || isIntegral!K || is(K == enum), "Unsupported map key");
                    K key = read!K(-2);
                    require(key !in result, Failure.argument, "Duplicate converted key");
                    charge(K.sizeof + E.sizeof);
                    result[key] = read!E(-1);
                }
                else
                {
                    auto key = read!size_t(-2);
                    require(key > 0 && key <= result.length, Failure.argument,
                            "Expected dense array keys");
                    result[key - 1] = read!E(-1);
                }
                seen++;
                lua_settop(state, base);
            }
            static if (hasUDA!(T, ScriptRecord))
            {
                static foreach (i, name; FieldNameTuple!T)
                    static if (!isInstanceOf!(Nullable, Fields!T[i]))
                        require(present[i], Failure.argument, "Missing record field " ~ name);
            }
            else static if (!isAssociativeArray!T)
                require(seen == result.length, Failure.argument, "Sparse array");
            return result;
        }
        else
            static assert(false, "Unsupported Luau input: " ~ T.stringof);
    }
}

private template safeValue(T)
{
    static if (is(T == struct))
    {
        import std.meta : allSatisfy;

        enum safeValue = __traits(isPOD, T) && allSatisfy!(.safeValue, Fields!T);
    }
    else static if (isStaticArray!T)
        enum safeValue = safeValue!(typeof(T.init[0]));
    else
        enum safeValue = isIntegral!T || isFloatingPoint!T || is(T == bool) || is(T == enum);
}

private template ownsReferences(T)
{
    static if (is(T == Ref!k, int k) || is(T == Value))
        enum ownsReferences = true;
    else static if (hasUDA!(T, ScriptRecord))
    {
        import std.meta : anySatisfy;

        enum ownsReferences = anySatisfy!(.ownsReferences, Fields!T);
    }
    else static if (isTuple!T)
    {
        import std.meta : anySatisfy;

        enum ownsReferences = anySatisfy!(.ownsReferences, T.Types);
    }
    else static if (is(T == Nullable!U, U))
        enum ownsReferences = ownsReferences!U;
    else static if (isAssociativeArray!T)
        enum ownsReferences = ownsReferences!(ValueType!T);
    else static if (isArray!T && !isSomeString!T)
        enum ownsReferences = ownsReferences!(typeof(T.init[0]));
    else
        enum ownsReferences = false;
}

// Adopt the fresh retentions produced by a field conversion. Track the controls
// independently of subsequent edits the host may make to the D field or array.
private void visitControls(T)(ref T value, scope void delegate(Control) visit)
{
    static if (is(T == Ref!k, int k))
    {
        visit(value.control);
    }
    else static if (is(T == Value))
        value.match!((ref v) { visitControls(v, visit); });
    else static if (is(T == Nullable!U, U))
    {
        if (!value.isNull)
            visitControls(value.get, visit);
    }
    else static if ((!isSomeString!T && isArray!T) || isAssociativeArray!T)
        foreach (ref item; value)
            visitControls(item, visit);
    else static if (hasUDA!(T, ScriptRecord))
                {
                foreach (ref item; value.tupleof)
                    visitControls(item, visit);
            }
            else static if (isTuple!T)
                foreach (ref item; value.expand)
                    visitControls(item, visit);
}

private void releaseConverted(T)(ref T value)
{
    static if (is(T == Value))
        value.match!((ref item) { releaseConverted(item); });
    else static if (is(T == Ref!k, int k))
        value.release();
    else static if (is(T == Nullable!U, U))
    {
        if (!value.isNull)
            releaseConverted(value.get);
    }
    else static if (hasUDA!(T, ScriptRecord))
    {
        foreach (ref item; value.tupleof)
            releaseConverted(item);
    }
    else static if (isTuple!T)
    {
        foreach (ref item; value.expand)
            releaseConverted(item);
    }
    else static if ((!isSomeString!T && isArray!T) || isAssociativeArray!T)
        foreach (ref item; value)
            releaseConverted(item);
}

/// Native owner for host factories. Closing it invalidates every live wrapper it owns.
final class ObjectScope
{
    private VM owner;
    private bool closed;
    private bool[long] ids;
    private this(VM vm)
    {
        owner = vm;
    }

    /// Take ownership of an object of a registered `hostOwned` class.
    T adopt(T)(T object) if (is(T == class))
    {
        owner.check();
        require(!closed && object !is null, Failure.invalidReference, "Invalid object scope");
        auto ownership = typeid(object) in owner.scriptOwned;
        require(ownership && !*ownership, Failure.configuration,
                "Expected registered host-owned class");
        auto existing = cast(void*) object in owner.identities;
        auto id = existing ? *existing : owner.attach(object);
        auto entry = id in owner.objects;
        require(!entry.owner || entry.owner is this, Failure.configuration,
                "Object already has another owner");
        entry.owner = this;
        ids[id] = true;
        return object;
    }

    /// Revoke every object of this scope.
    void close()
    {
        owner.threadCheck();
        if (closed)
            return;
        closed = true;
        foreach (id; ids.keys)
            owner.forget(id);
        ids = null;
    }
}

/// Host memory counted against `Limits.nativeBytes`. See `VM.reserveNative`.
final class NativeReservation
{
    private VM owner;
    private size_t bytes;
    private this(VM vm, size_t bytes)
    {
        owner = vm;
        this.bytes = bytes;
    }

    /// Return the bytes to the budget. Later calls do nothing.
    void release()
    {
        owner.threadCheck();
        if (owner.state)
            owner.nativeBytes -= bytes;
        bytes = 0;
    }
}

/// A host retention of a script-owned object. See `VM.lease`.
final class ObjectLease
{
    private VM owner;
    private long id;
    private this(VM vm, long id)
    {
        owner = vm;
        this.id = id;
    }

    /// Let the object end with its last wrapper. Later calls do nothing.
    void release()
    {
        owner.threadCheck();
        // An invalidated object has no entry. Identities are never reused.
        if (auto entry = id in owner.objects)
            if (--entry.leases == 0 && !entry.wrapper)
                owner.forget(id);
        id = 0;
    }
}

private final class Control
{
    VM owner;
    int slot;
    string source;
    ReferenceScope scopeOwner;
    this(VM owner)
    {
        this.owner = owner;
    }
}
/// Owner of independent retentions. Close at a safe point on the VM thread.
final class ReferenceScope
{
    private VM owner;
    private bool closed;
    private Control first;
    private bool[Control] others;
    private this(VM vm)
    {
        owner = vm;
    }

    private void adopt(Control c)
    {
        // Most typed callbacks borrow a single handle. Store that control
        // directly and allocate an index only for additional retentions.
        if (!first)
            first = c;
        else
            others[c] = true;
        c.scopeOwner = this;
    }

    /// Retain a handle until this scope closes.
    Ref!k keep(int k)(Ref!k value)
    {
        owner.check();
        require(!closed && value.vm is owner, Failure.invalidReference, "Invalid reference scope");
        auto refValue = value.retain();
        adopt(refValue.control);
        return refValue;
    }

    /// Release every handle of this scope.
    void close()
    {
        owner.threadCheck();
        if (closed)
            return;
        closed = true;
        if (first)
            first.drop();
        foreach (control, unused; others)
        {
            control.scopeOwner = null;
            control.drop();
        }
        others = null;
    }
}

private void drop(Control control)
{
    if (!control || !control.owner)
        return;
    auto owner = control.owner;
    owner.threadCheck();
    if (control.slot > 0 && owner.state)
    {
        lua_unref(owner.state, control.slot);
        owner.liveRefs--;
    }
    if (control.scopeOwner)
    {
        if (control.scopeOwner.first is control)
            control.scopeOwner.first = null;
        else
            control.scopeOwner.others.remove(control);
        control.scopeOwner = null;
    }
    control.slot = 0;
    control.owner = null;
}

/// Handle of a table. Access is raw and never runs a metamethod.
alias Table = Ref!(Tag.table);
/// Handle of a function.
alias Function = Ref!(Tag.function_);
/// Handle of a coroutine.
alias Thread = Ref!(Tag.thread);
/// Handle of a byte buffer.
alias Buffer = Ref!(Tag.buffer);

/// An owned handle of a Luau value. Copies share one retention, so releasing one expires all.
struct Ref(int kind) if (kind >= Tag.table && kind <= Tag.buffer)
{
    private Control control;
    private VM vm()
    {
        require(control && control.owner, Failure.invalidReference, "Empty or released reference");
        control.owner.check();
        require(control.slot > 0, Failure.invalidReference, "Released reference");
        return control.owner;
    }

    /// Give up the retention. Later calls do nothing.
    void release()
    {
        drop(control);
    }

    /// Whether this live handle comes from `owner`.
    bool belongsTo(VM owner)
    {
        return vm is owner;
    }

    /// Create an independent handle of the same value.
    typeof(this) retain()
    {
        auto owner = vm;
        owner.push(this);
        scope (exit)
            owner.pop();
        return typeof(this)(owner.retainAt(-1));
    }

    static if (kind == Tag.function_) /// View the function as a D delegate. It works as long as this handle.
        D asDelegate(D)() if (isDelegate!D)
        {
            auto aliasRef = this;
            ReturnType!D invoke(Parameters!D args)
            {
                return aliasRef.call!(ReturnType!D)(args);
            }

            return &invoke;
        }

    static if (kind == Tag.function_) /// Call the function and convert its results. A script error arrives as `LuauException`.
        T call(T = void, Args...)(Args args)
        {
            auto owner = vm;
            require(owner.active < owner.limits.depth
                    && args.length <= owner.limits.arguments, Failure.limit, "Call limit");
            auto access = owner.access();
            owner.active++;
            scope (exit)
                owner.active--;
            owner.push(this);
            foreach (ref arg; args)
                owner.push(arg);
            char[1024] trace = void;
            char[201] source = void;
            if (auto status = mx_call(owner.state, args.length,
                    owner.allowance.total!"nsecs", trace.ptr, trace.length,
                    source.ptr, source.length))
                throw nativeFailure(owner.state, status, source[0]
                        ? diagnosticText(fromStringz(source.ptr)) : control.source,
                        diagnosticText(fromStringz(trace.ptr)));
            int count = lua_gettop(owner.state) - access.base;
            require(count <= owner.limits.results, Failure.limit, "Result limit");
            static if (isTuple!T)
                {
                require(count == T.Types.length, Failure.argument, "Return count mismatch");
                T result;
                scope (failure)
                    releaseConverted(result);
                static foreach (i, E; T.Types)
                    result[i] = owner.read!E(access.base + cast(int) i + 1);
                return result;
            }
            else static if (!is(T == void))
                {
                require(count == 1, Failure.argument, "Expected exactly one result");
                return owner.read!T(-1);
            }
        }

    static if (kind == Tag.userdata)
    {
        /// The nominal object behind this userdata.
        T object(T)() if (is(T : NominalObject))
        {
            auto owner = vm;
            owner.push(this);
            return owner.take!T();
        }

        /// Copy out a `@ScriptValue` if the userdata has exactly this type.
        bool tryCopy(T)(out T value) if (hasUDA!(T, ScriptValue))
        {
            static assert(safeValue!T && __traits(isPOD, T));
            auto owner = vm;
            auto meta = typeid(T) in owner.metatables;
            if (!meta)
                return false;
            owner.push(this);
            scope (exit)
                owner.pop();
            return mx_copyvalue(owner.state, -1, meta.control.slot, &value, T.sizeof) != 0;
        }
    }

    static if (kind == Tag.table)
    {
        /// Identity, not content.
        bool sameTable(Table other)
        {
            auto owner = vm;
            require(other.vm is owner, Failure.invalidReference, "Foreign table");
            auto base = lua_gettop(owner.state);
            scope (exit)
                lua_settop(owner.state, base);
            owner.push(this);
            owner.push(other);
            return lua_topointer(owner.state, -1) == lua_topointer(owner.state, -2);
        }

        /// Also true for a protected metatable.
        bool hasMetatable()
        {
            auto owner = vm;
            owner.push(this);
            auto op = Operation(code: OpCode.tableMeta);
            owner.run(op, 1);
            return op.slot != 0;
        }

        /// Count entries of any key, stopping at `limit`.
        size_t countUpTo(size_t limit)
        {
            auto owner = vm;
            owner.push(this);
            auto op = Operation(code: OpCode.boundedCount, size: limit);
            owner.run(op, 1);
            return op.size;
        }

        /// Make the table read-only for scripts and for the host.
        void freeze()
        {
            auto owner = vm;
            owner.push(this);
            owner.run(OpCode.freeze, 1);
        }

        /// Whether the key has a value.
        bool contains(K)(K key)
        {
            auto owner = vm;
            auto access = owner.access();
            owner.push(this);
            owner.push(key);
            owner.run(OpCode.rawGet, 2);
            return lua_type(owner.state, -1) != Tag.nil;
        }

        /// Clear one key.
        void remove(K)(K key)
        {
            set(key, Value(null));
        }
        /// Snapshot all raw entries, retaining identity-bearing keys and values.
        /// Each entry owns its references until release or VM close.
        TableEntry[] snapshot()(size_t maxEntries = size_t.max, size_t maxStringBytes = size_t.max)
        {
            auto owner = vm;
            auto access = owner.access();
            owner.enterConversion();
            scope (exit)
                owner.conversion.level--;
            owner.push(this);
            immutable table = access.base + 1;
            TableEntry[] entries;
            scope (failure)
                foreach (ref item; entries)
                    item.release();
            for (int at = owner.nextEntry(table, 0); at >= 0; at = owner.nextEntry(table, at))
            {
                require(entries.length < maxEntries, Failure.limit, "Raw table entry limit");
                foreach (index; [-2, -1])
                    if (lua_type(owner.state, index) == Tag.string)
                    {
                        size_t bytes = lua_objlen(owner.state, index);
                        require(bytes <= maxStringBytes, Failure.limit, "Raw table string budget");
                        maxStringBytes -= bytes;
                    }
                owner.charge(TableEntry.sizeof);
                TableEntry item;
                scope (failure)
                    item.release();
                item.key = owner.read!Value(-2);
                item.value = owner.read!Value(-1);
                entries ~= item;
                lua_settop(owner.state, table);
            }
            return entries;
        }

        /// Copy the table into an associative array.
        T[K] snapshot(K, T)()
        {
            auto owner = vm;
            auto access = owner.access();
            owner.push(this);
            return owner.read!(T[K])(-1);
        }

        /// Read one key as `T`.
        T get(T, K)(K key)
        {
            auto owner = vm;
            auto access = owner.access();
            owner.push(this);
            owner.push(key);
            owner.run(OpCode.rawGet, 2);
            return owner.read!T(-1);
        }

        /// Write one key.
        void set(K, V)(K key, V value)
        {
            setValue!false(key, value);
        }

        private void setValue(bool frozen, K, V)(K key, V value)
        {
            auto owner = vm;
            auto access = owner.access();
            owner.push(this);
            owner.push(key);
            owner.marshal!frozen(value);
            owner.run(OpCode.rawSet, 3);
        }
    }
    static if (kind == Tag.buffer)
    {
        private ubyte[] view()
        {
            auto owner = vm;
            owner.push(this);
            scope (exit)
                owner.pop();
            size_t n;
            auto ptr = cast(ubyte*) lua_tobuffer(owner.state, -1, &n);
            return ptr[0 .. n];
        }

        /// Size in bytes.
        size_t length()
        {
            return view.length;
        }

        /// Copy a range out.
        ubyte[] read(size_t offset, size_t count)
        {
            auto data = view;
            require(offset <= data.length && count <= data.length - offset
                    && count <= vm.limits.copyBytes, Failure.argument, "Buffer read bounds");
            return data[offset .. offset + count].dup;
        }

        /// Copy a range in.
        void write(size_t offset, const(ubyte)[] bytes)
        {
            auto data = view;
            require(offset <= data.length && bytes.length <= data.length - offset
                    && bytes.length <= vm.limits.copyBytes, Failure.argument,
                    "Buffer write bounds");
            data[offset .. offset + bytes.length] = bytes[];
        }

        /// Copy everything out.
        ubyte[] copyBytes()
        {
            return read(0, length);
        }
    }
}

/// One argument of a manual binding. It expires when the call returns.
struct Borrowed
{
    private CallContext frame;
    private int index;

    /// Convert the argument. Handles in the result expire with the call.
    T read(T)()
    {
        require(frame !is null, Failure.invalidReference, "Empty borrowed value");
        frame.check();
        auto value = frame.owner.read!T(index);
        static if (ownsReferences!T)
        {
            if (!frame.roots)
                frame.roots = frame.owner.referenceScope();
            visitControls(value, &frame.roots.adopt);
        }
        return value;
    }

    /// Convert the argument into handles that the caller releases.
    T retain(T)() if (ownsReferences!T)
    {
        require(frame !is null, Failure.invalidReference, "Empty borrowed value");
        frame.check();
        return frame.owner.read!T(index);
    }
}

/// Arguments and results of one call to a manual binding.
final class CallContext
{
    private VM owner;
    private ReferenceScope roots;
    private int count, results;
    private this(VM owner)
    {
        this.owner = owner;
        count = lua_gettop(owner.state);
        require(count <= owner.limits.arguments, Failure.limit, "Argument limit");
    }

    /// Revoke the frame and the borrowed references that it handed out.
    private void expire()
    {
        auto borrowed = roots;
        roots = null;
        owner = null;
        if (borrowed)
            borrowed.close();
    }

    private void check()
    {
        require(owner !is null, Failure.invalidReference, "Expired callback frame");
        owner.threadCheck();
        require(owner.frame is this, Failure.invalidReference, "Expired callback frame");
    }

    /// Number of arguments, including a receiver.
    @property int length()
    {
        check();
        return count;
    }

    /// One argument, counted from zero.
    Borrowed argument(int index)
    {
        check();
        require(index >= 0 && index < count, Failure.argument, "Argument index out of range");
        return Borrowed(this, index + 1);
    }

    /// Add one result. Use `transfer` for a fresh handle.
    void append(T)(T result)
    {
        check();
        results += owner.publish(result);
        require(results <= owner.limits.results, Failure.limit, "Result limit");
    }
}

private final class PrintCallback : Callback
{
    private Rate messageRate, byteRate;
    private Meter messages, bytes;

    this(VM vm)
    {
        import core.time : seconds;

        owner = vm;
        with (vm.limits)
        {
            messageRate = Rate(logMessagesPerSecond, 1.seconds, logMessagesPerSecond);
            byteRate = Rate(logBytesPerSecond, 1.seconds, logBytesPerSecond);
        }
    }

    override int invoke()
    {
        owner.effect();
        immutable now = MonoTime.currTime;
        if (!messages.take(messageRate, now))
        {
            ++owner.droppedMessages;
            return 0;
        }
        auto line = format();
        if (!bytes.take(byteRate, now, line.length))
        {
            ++owner.droppedMessages;
            return 0;
        }
        owner.loggedBytes += line.length;
        ++owner.loggedMessages;
        if (owner.logSink)
            owner.logSink(line);
        return 0;
    }

    private string format()
    {
        import std.array : appender;

        auto line = appender!string;
        immutable limit = owner.limits.logMessageBytes;
        foreach (index; 1 .. lua_gettop(owner.state) + 1)
        {
            if (index > 1)
                line ~= '\t';
            line ~= describe(index, limit);
            if (line[].length >= limit)
                break;
        }
        return clip(line[], limit);
    }

    private const(char)[] describe(int index, size_t limit)
    {
        import std.utf : validate;

        switch (lua_type(owner.state, index))
        {
        case Tag.nil:
            return "nil";
        case Tag.boolean:
            return lua_toboolean(owner.state, index) ? "true" : "false";
        case Tag.number:
            return numberText(lua_tonumberx(owner.state, index, null));
        case Tag.string:
            size_t size;
            auto text = clip(lua_tolstring(owner.state, index, &size)[0 .. size], limit);
            try
                validate(text);
            catch (Exception)
                return "<bytes>";
            return text;
        default:
            return "<value>";
        }
    }
}

private final class ManualCallback : Callback
{
    Declaration contract;
    void delegate(CallContext) handler;
    this(VM vm, Declaration contract, void delegate(CallContext) handler)
    {
        owner = vm;
        this.contract = contract;
        this.handler = handler;
    }

    void delegate(CallContext) receiver;
    override int invoke()
    {
        if (!contract.query)
            owner.effect();
        require(owner.permits(contract.capability), Failure.permission, "Missing capability");
        auto frame = new CallContext(owner);
        owner.frame = frame;
        scope (exit)
            frame.expire();
        int offset;
        if (receiver)
        {
            receiver(frame);
            offset = 1;
        }
        bool matches(ref Declaration d)
        {
            if (frame.count - offset > d.parameters.length)
                return false;
            foreach (i, p; d.parameters)
            {
                if (i + offset >= frame.count)
                {
                    if (!p.optional && p.type.kind != TypeKind.optional)
                        return false;
                }
                else if (p.type.kind == TypeKind.singleton)
                {
                    if (lua_type(owner.state, cast(int) i + 1 + offset) != Tag.string)
                        return false;
                    size_t n;
                    auto data = lua_tolstring(owner.state, cast(int) i + 1 + offset, &n);
                    if (data[0 .. n] != p.type.name)
                        return false;
                }
            }
            return true;
        }

        size_t arity(ref Declaration d)
        {
            return d.type.kind == TypeKind.pack ? d.type.children.length : 1;
        }

        Declaration* selected;
        if (contract.overloads.length)
        {
            foreach (ref d; contract.overloads)
                if (matches(d))
                {
                    require(!selected || arity(*selected) == arity(d),
                            Failure.argument, "Ambiguous manual result arity");
                    selected = &d;
                }
        }
        else if (matches(contract))
            selected = &contract;
        require(selected !is null, Failure.argument, "Invalid manual arguments");
        handler(frame);
        require(frame.results == arity(*selected), Failure.argument,
                "Manual result count mismatch");
        if (!owner.shapes.length)
            return frame.results;
        if (selected.type.kind == TypeKind.pack)
        {
            foreach (i, ref type; selected.type.children)
                owner.checkNominalResult(type, frame.count + 1 + cast(int) i);
        }
        else
            owner.checkNominalResult(selected.type, -1);
        return frame.results;
    }
}

private abstract class Callback
{
    VM owner;
    size_t bodyBytes()
    {
        return typeid(this).initializer.length;
    }

    abstract int invoke();
}

private final class Accessor(T, bool writing) : Callback
{
    Function[string] methods;
    this(VM owner)
    {
        this.owner = owner;
    }

    override int invoke()
    {
        static if (writing)
            owner.effect();
        auto self = owner.read!T(1);
        require(lua_type(owner.state, 2) == Tag.string, Failure.argument, "Expected member name");
        size_t bytes;
        auto data = lua_tolstring(owner.state, 2, &bytes);
        require(bytes <= 128, Failure.argument, "Invalid member name");
        // Immutable VM string rooted by argument 2. Used for lookup only, never stored.
        auto key = cast(string) data[0 .. bytes];
        static if (!writing)
            if (auto method = key in methods)
                {
                owner.push(*method);
                return 1;
            }
        static foreach (name; __traits(allMembers, T))
        {
            static if (!is(MemberOwner!(T, name) == void))
            {
                {
                    alias original = MemberOwner!(T, name);
                    alias m = Member!(original, name);
                    if (key == publicName!m && owner.permits(requiredCapability!m))
                    {
                        static if (!writing && (!isSomeFunction!m
                                || (functionAttributes!m & FunctionAttribute.property)))
                        {
                            static if (isSomeFunction!m && !hasUDA!(m, Query))
                                owner.effect();
                            return owner.publish(__traits(getMember, self, name));
                        }
                        else static if (writing && !hasUDA!(T, ScriptValue) && isSomeFunction!m
                                && (functionAttributes!m & FunctionAttribute.property)
                                && __traits(getOverloads, original, name).length == 2)
                        {
                            auto value = owner.read!(ReturnType!m)(3);
                            static if (ownsReferences!(typeof(value)))
                            {
                                auto roots = owner.referenceScope();
                                visitControls(value, &roots.adopt);
                            }
                            scope (exit)
                            {
                                static if (ownsReferences!(typeof(value)))
                                    roots.close();
                            }
                            __traits(getMember, self, name) = value;
                            return 0;
                        }
                        else static if (writing && !hasUDA!(T, ScriptValue)
                                && !isSomeFunction!m && !hasUDA!(typeof(m), EventBinding)
                                && !hasUDA!(m, ReadOnly) && is(typeof(m) == Unqual!(typeof(m))))
                        {
                            auto value = owner.read!(typeof(m))(3);
                            static if (ownsReferences!(typeof(m)))
                            {
                                auto roots = new ReferenceScope(owner);
                                visitControls(value, &roots.adopt);
                                auto entry = owner.identities[cast(void*) self] in owner.objects;
                                if (auto previous = publicName!m in entry.fields)
                                    previous.close();
                                entry.fields[publicName!m] = roots;
                            }
                            __traits(getMember, self, name) = value;
                            return 0;
                        }
                    }
                }
            }
        }
        static if (is(T : NominalObject))
        {
            auto shape = self.bindingType in owner.shapes;
            if (shape && shape.representation == typeid(self))
                if (auto member = key in shape.members)
                {
                    static if (!writing)
                        if (member.method != Function.init)
                            {
                            owner.push(member.method);
                            return 1;
                        }
                    if (!member.binding.declaration.query)
                        owner.effect();
                    auto handler = writing ? member.binding.write : member.binding.invoke;
                    require(handler !is null, Failure.argument, "Read-only member");
                    auto frame = new CallContext(owner);
                    owner.frame = frame;
                    scope (exit)
                        frame.expire();
                    handler(frame);
                    require(frame.results == (writing ? 0 : 1), Failure.argument,
                            "Invalid property result");
                    static if (!writing)
                        owner.checkNominalResult(member.binding.declaration.type, -1);
                    return frame.results;
                }
        }
        throw new LuauException(Failure.argument, "Unknown or inaccessible member");
    }
}

private int rank(alias fn)(VM vm, int count, int offset)
{
    if (count < 0 || count > Parameters!fn.length)
        return -1;
    int distance;
    static foreach (i, T; Parameters!fn)
    {
        {
            alias Base = DispatchType!T;
            int index = cast(int) i + offset + 1;
            auto tag = i < count ? lua_type(vm.state, index) : Tag.nil;
            if (tag == Tag.nil)
            {
                static if (!is(T == Nullable!U, U) && is(ParameterDefaults!fn[i] == void))
                    return -1;
            }
            else
            {
                if (tag != shape!T)
                    return -1;
                static if (is(Base == class))
                {
                    auto obj = mx_object(vm.state, index) in vm.objects;
                    if (!obj || !cast(Base) obj.instance)
                        return -1;
                    for (auto actual = typeid(obj.instance); actual !is typeid(Base);
                            actual = actual.base)
                        distance++;
                }
                static if (hasUDA!(Base, ScriptValue))
                {
                    auto meta = typeid(Base) in vm.metatables;
                    if (!meta || !mx_copyvalue(vm.state, index,
                            meta.control.slot, null, Base.sizeof))
                        return -1;
                }
                static if (is(Base == enum))
                {
                    auto name = vm.read!string(index);
                    bool found;
                    foreach (member; __traits(allMembers, Base))
                        if (name == member)
                            found = true;
                    if (!found)
                        return -1;
                }
            }
        }
    }
    return distance;
}

private final class OverloadGroup(T, string name, group...) : Callback
{
    Callback[group.length] candidates;
    override size_t bodyBytes()
    {
        auto total = super.bodyBytes();
        foreach (cb; candidates)
            total += cb.bodyBytes();
        return total;
    }

    this(VM vm)
    {
        owner = vm;
        static foreach (i, fn; group)
        {
            static if (__traits(identifier, fn) == "__ctor")
                candidates[i] = new TypedCallback!(fn, void, "", void, T)(vm);
            else static if (!name.length)
                candidates[i] = new TypedCallback!fn(vm);
            else
                candidates[i] = new TypedCallback!(fn, T, name)(vm);
        }
    }

    override int invoke()
    {
        int best = int.max;
        Callback chosen;
        enum offset = name.length ? 1 : 0;
        int count = lua_gettop(owner.state) - offset;
        static foreach (i, fn; group)
        {
            {
                auto score = rank!fn(owner, count, offset);
                if (score >= 0 && score <= best)
                {
                    chosen = score < best ? candidates[i] : null;
                    best = score;
                }
            }
        }
        require(chosen !is null, Failure.argument, "No unique matching overload");
        return chosen.invoke();
    }
}

private final class TypedCallback(alias fn, Receiver = void,
        string memberName = "", D = void, Construct = void) : Callback
{
    static if (!is(D == void))
    {
        D handler;
        bool query;
    }
    this(VM vm)
    {
        owner = vm;
    }

    override int invoke()
    {
        static if (!is(D == void))
        {
            if (!query)
                owner.effect();
        }
        else static if (!hasUDA!(fn, Query))
            owner.effect();
        alias P = Parameters!fn;
        alias Defaults = ParameterDefaults!fn;
        static assert(variadicFunctionStyle!fn == Variadic.no, "Variadic binding needs an adapter");
        require(owner.permits(requiredCapability!fn), Failure.permission, "Missing capability");
        static if (is(Receiver == void))
            enum offset = 0;
        else
        {
            enum offset = 1;
            auto self = owner.read!Receiver(1);
        }
        auto count = lua_gettop(owner.state) - offset;
        require(count <= P.length && count <= owner.limits.arguments,
                Failure.argument, "Extra arguments");
        Tuple!P args;
        static if (ownsReferences!(typeof(args)))
        {
            scope argumentRoots = new ReferenceScope(owner);
        }
        scope (exit)
        {
            static if (ownsReferences!(typeof(args)))
                argumentRoots.close();
        }
        enum countDelegates = (() {
                size_t n;
                static foreach (T; P)
                    static if (isDelegate!T)
                        n++;
                return n;
            })();
        static if (countDelegates)
        {
            Function[countDelegates] scopedFunctions;
            size_t nextFunction;
        }
        scope (exit)
        {
            static if (countDelegates)
                foreach (ref f; scopedFunctions)
                    f.release();
        }
        static foreach (i, T; P)
        {
            {
                static assert((ParameterStorageClassTuple!fn[i] & (
                        ParameterStorageClass.ref_ | ParameterStorageClass.out_ | ParameterStorageClass.lazy_)) == 0,
                        "Unsupported parameter storage: " ~ ParameterIdentifierTuple!fn[i]);
                static if (isDelegate!T)
                {
                    require(count > i, Failure.argument, "Missing callback argument");
                    auto f = owner.read!Function(i + 1 + offset);
                    scopedFunctions[nextFunction++] = f;
                    args[i] = f.asDelegate!T();
                }
                else static if (!is(Defaults[i] == void))
                {
                    if (count <= i || lua_type(owner.state, i + 1 + offset) == Tag.nil)
                        args[i] = Defaults[i];
                    else
                        args[i] = owner.read!T(i + 1 + offset);
                }
                else
                {
                    static if (is(T == Nullable!U, U))
                    {
                        if (count > i)
                            args[i] = owner.read!T(i + 1 + offset);
                    }
                    else
                    {
                        require(count > i, Failure.argument, "Missing argument");
                        args[i] = owner.read!T(i + 1 + offset);
                    }
                }
                static if (ownsReferences!T)
                    visitControls(args[i], &argumentRoots.adopt);
            }
        }
        static if (!is(Construct == void))
        {
            static if (is(Construct == struct))
                owner.push(Construct(args.expand));
            else
                owner.push(new Construct(args.expand));
            return 1;
        }
        else
        {
            static if (!is(D == void))
                alias callable = handler;
            else static if (is(Receiver == void))
                alias callable = fn;
            else
                scope auto callable = (ref Tuple!P values) {
                    return __traits(getMember, self, memberName)(values.expand);
                };
            static if (is(ReturnType!fn == void))
            {
                static if (!is(Receiver == void))
                    callable(args);
                else
                    callable(args.expand);
                return 0;
            }
            else
            {
                static if (!is(Receiver == void))
                    return owner.publish(callable(args));
                else
                    return owner.publish(callable(args.expand));
            }
        }
    }
}

private extern (C) int dispatchCallback(void* token, State* state, char* message, size_t size) nothrow
{
    auto cb = cast(Callback) token;
    try
    {
        cb.owner.check();
        auto budget = cb.owner.beginBoundary();
        scope (exit)
            cb.owner.conversion = budget;
        auto wasCallback = cb.owner.inCallback;
        cb.owner.inCallback = true;
        scope (exit)
            cb.owner.inCallback = wasCallback;
        auto priorFrame = cb.owner.frame;
        cb.owner.frame = null;
        scope (exit)
            cb.owner.frame = priorFrame;
        auto previous = cb.owner.state;
        cb.owner.state = state;
        scope (exit)
            cb.owner.state = previous;
        require(lua_gettop(state) <= cb.owner.limits.arguments, Failure.limit,
                "Callback argument limit");
        auto results = cb.invoke();
        require(results <= cb.owner.limits.results, Failure.limit, "Callback result limit");
        return results;
    }
    catch (Exception ex)
    {
        // Foreign exception messages can contain host paths or credentials.
        auto error = cast(LuauException) ex;
        if (!error)
            cb.owner.reportNative(ex);
        string source = error ? error.diagnostic.source : "";
        string trace = error ? error.diagnostic.trace : "";
        mx_failure_site(state, source.ptr, source.length, trace.ptr, trace.length);
        auto safe = clip(error ? error.msg : "Native callback failed", size - 1);
        message[0 .. safe.length] = safe[];
        message[safe.length] = 0;
        return -1 - cast(int)(error ? error.diagnostic.kind : Failure.nativeFailure);
    }
    catch (Throwable)
    {
        abort();
    }
}

// DUB source dependencies inherit the consumer's -unittest switch.
version (MeykolauTests)  : private __gshared VM fixture;
private __gshared int exits;
private string callbackResult(string input)
{
    scope (exit)
        exits++;
    if (input == "fail")
        throw new Exception("expected failure");
    return input ~ "!";
}

private string nested()
{
    scope (exit)
        exits++;
    return fixture.execute!string("return result('nested')", "inner");
}

unittest
{
    import std.exception : enforce, assertThrown;

    auto baseline = mx_open(32 << 20, 0);
    enforce(baseline !is null);
    auto allocations = mx_attempts(baseline);
    mx_close(baseline);
    foreach (n; 1 .. allocations + 2)
    {
        auto handle = mx_open(32 << 20, n);
        if (handle)
            mx_close(handle);
    }
    enforce(mx_open(1, 0) is null);
    foreach (deadline; [Duration.zero, -1.msecs, Duration.max])
    {
        VMOptions invalid;
        invalid.limits.deadline = deadline;
        assertThrown!LuauException(new VM(invalid));
    }
    auto vm = new VM;
    scope (exit)
        vm.close();
    fixture = vm;
    scope (exit)
        fixture = null;
    vm.registerFunction!callbackResult("result");
    vm.registerFunction!nested("nested");
    auto chunk = compile("return nested()", "outer");
    auto f = vm.load(chunk);
    enforce(f.call!string() == "nested!" && exits == 2);
    assertThrown!LuauException(vm.execute("result('fail')", "expected"));
    enforce(exits == 3 && lua_gettop(vm.state) == 0);
    assertThrown!LuauException(vm.execute("error({})", "object"));
    foreach (ordinal; 1 .. 1000)
    {
        auto trial = new VM;
        scope (exit)
            trial.close();
        auto start = mx_attempts(trial.state);
        mx_fail(trial.state, start + ordinal);
        try
        {
            trial.registerFunction!callbackResult("result");
            enforce(trial.execute!string("return result(string.rep('a', 10000))",
                    "oom").length == 10_001);
        }
        catch (LuauException)
        {
        }
        if (trial.state)
        {
            enforce(lua_gettop(trial.state) == 0 && trial.liveRefs == 0);
            if (mx_attempts(trial.state) < 1)
                throw new Exception("allocator inactive");
            if (ordinal > mx_attempts(trial.state) - start)
                break;
        }
        enforce(ordinal < 999, "Fault sweep did not terminate");
    }
    foreach (i; 0 .. 200)
    {
        auto fresh = new VM;
        scope (exit)
            fresh.close();
        auto table = fresh.newTable();
        auto aliasCopy = table;
        foreach (j; 0 .. 10)
        {
            auto independent = table.retain();
            independent.set("index", j);
            enforce(table.get!int("index") == j);
            independent.release();
        }
        table.release();
        assertThrown!LuauException(aliasCopy.get!int("index"));
        enforce(fresh.referenceCount == 0);
    }
}

unittest
{
    import std.exception : enforce, assertThrown;

    VMOptions options;
    options.limits.deadline = 25.msecs;
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    foreach (source; [
        "while true do end",
        "while true do pcall(function() while true do end end) end",
        "coroutine.wrap(function() while true do end end)()"
    ])
        assertThrown!LuauException(vm.execute(source, "deadline"));
    enforce(vm.execute!int("return 2", "next") == 2);
    auto seq = vm.execute!(int[])("return {1,2,3}", "array");
    enforce(seq == [1, 2, 3]);
    auto map = vm.execute!(int[string])("return {a=3,b=4}", "map");
    enforce(map["b"] == 4);
    foreach (source; [
        "return {[1]=1,[3]=3}", "return {1,2,b=3}", "return {1,'1'}"
    ])
        assertThrown!LuauException(vm.execute!(int[])(source, "shape"));
    foreach (source; [
        "return 0/0", "return math.huge", "return 1.1", "return 2^53",
        "return '42'"
    ])
        assertThrown!LuauException(vm.execute!long(source, "integer"));
    auto pack = vm.execute!(Returns!(int, Nullable!string, int))("return 2,nil,3", "pack");
    enforce(pack[0] == 2 && pack[1].isNull && pack[2] == 3);
    assertThrown!LuauException(vm.execute!string("return string.char(255)", "utf8"));
    auto raw = vm.execute!ByteString("return string.char(255,0,10)", "bytes");
    enforce(raw.bytes == [255, 0, 10]);
    enforce(vm.execute!string("return 'a' .. string.char(0) .. 'b'", "nul") == "a\0b");
    auto buffer = vm.newBuffer(4);
    scope (exit)
        buffer.release();
    buffer.write(1, [1, 2]);
    enforce(buffer.copyBytes() == [0, 1, 2, 0]);
    assertThrown!LuauException(buffer.read(size_t.max, 1));
    auto echo = vm.execute!Function("return function(x) return x end", "echo");
    scope (exit)
        echo.release();
    enforce(echo.call!(int[])(seq) == seq);
    enforce(echo.call!(int[string])(map)["a"] == 3);
    auto other = new VM;
    scope (exit)
        other.close();
    auto foreign = other.newTable();
    assertThrown!LuauException(echo.call(foreign));
    bool rejected;
    auto thread = new NativeThread({
        try
        {
            vm.close();
        }
        catch (LuauException)
        {
            rejected = true;
        }
    });
    thread.start();
    thread.join();
    enforce(rejected);
}

@ScriptClass(Ownership.scriptOwned)
private class Sample
{
    @Expose int size()
    {
        return 7;
    }
}

private Sample createSample()
{
    return new Sample;
}

unittest
{
    import std.exception : enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!Sample();
    vm.registerFunction!createSample("sample");
    auto sample = vm.execute!Sample(
            "local x = sample(); assert(x:size() == 7); return x", "ownership");
    auto lease = vm.lease(sample);
    vm.collect();
    enforce(vm.stats.objects == 1);
    lease.release();
    lease.release();
    enforce(vm.stats.objects == 0);
    vm.execute("for i=1,2000 do sample() end", "transient");
    GC.collect();
    vm.collect();
    enforce(vm.stats.objects == 0);
}

unittest
{
    import std.exception : assertThrown, enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    Borrowed escaped;
    Table saved;
    auto scopeOwner = vm.referenceScope();
    Declaration declaration;
    declaration.name = "keep";
    declaration.kind = MemberKind.function_;
    declaration.parameters = [
        Parameter("input", ApiType.record([ApiField("value", apiType!int())]), false)
    ];
    declaration.type = apiType!int();
    vm.registerManual(declaration, (CallContext call) {
        enforce(call.length == 1);
        escaped = call.argument(0);
        auto t = escaped.retain!Table();
        scope (exit)
            t.release();
        saved = scopeOwner.keep(t);
        call.append(t.get!int("value"));
    });
    enforce(vm.execute!int("return keep({value = 12})", "borrow") == 12);
    assertThrown!LuauException(escaped.retain!Table());
    enforce(saved.get!int("value") == 12);
    scopeOwner.close();
    assertThrown!LuauException(saved.contains("value"));
}

unittest
{
    import std.exception : enforce, assertThrown;
    import core.time : msecs;

    auto vm = new VM;
    auto token = vm.cancellation;
    scope (exit)
        vm.close();
    auto fn = vm.load(compile(
            "while true do pcall(function() coroutine.wrap(function() while true do end end)() end) end",
            "cancel"));
    auto worker = new NativeThread({
        NativeThread.sleep(5.msecs);
        token.request();
    });
    worker.start();
    scope (exit)
        worker.join();
    try
    {
        fn.call();
        throw new Exception("Cancellation failed");
    }
    catch (LuauException ex)
    {
        enforce(ex.diagnostic.kind == Failure.cancelled && ex.msg == "VM execution cancelled");
    }
    assertThrown!LuauException(vm.execute("return 1", "sticky"));
}

unittest
{
    import std.exception : enforce, assertThrown;

    VMOptions options;
    options.limits.logMessagesPerSecond = 2;
    options.limits.logMessageBytes = 32;
    string[] logs;
    options.logSink = (line) { logs ~= line; };
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    vm.execute(q{
        assert(os == nil and io == nil and debug == nil and getfenv == nil)
        assert(setfenv == nil and loadstring == nil and newproxy == nil and collectgarbage == nil)
        assert(gcinfo == nil and coroutine.finally == nil and table.foreach == nil and table.foreachi == nil)
        assert(not pcall(rawset, math, "abs", false))
        local obj = setmetatable({}, {__tostring = function() error("unexpected formatter") end})
        print(obj, 7)
        print("ok")
        print("too many")
        local other = {}
        setmetatable(other,{__index = {ok = true}})
        assert(other.ok)
        localOnly = 1
    }, "sandbox");
    enforce(logs == ["<value>\t7", "ok"] && vm.stats.logDropped == 1);
    enforce(vm.execute!bool("return localOnly == nil", "isolated"));
    assertThrown!LuauException(vm.setGlobal("late", 1));
}

unittest
{
    import std.exception : enforce, assertThrown;

    static foreach (T; AliasSeq!(byte, ubyte, short, ushort, int, uint))
    {
        enforce(number!T(T.min) == T.min && number!T(T.max) == T.max);
        assertThrown!LuauException(number!T(cast(double) T.min - 1));
        assertThrown!LuauException(number!T(cast(double) T.max + 1));
        assertThrown!LuauException(number!T(1.25));
    }
    auto a = new VM;
    scope (exit)
        a.close();
    auto b = new VM;
    scope (exit)
        b.close();
    a.register!Sample();
    a.registerFunction!createSample("sample");
    auto f = a.execute!Function("return function() end", "foreign");
    auto thread = a.execute!Thread("return coroutine.create(function() end)", "foreign");
    auto userData = a.execute!OpaqueUserdata("return sample()", "foreign");
    auto buffer = a.newBuffer(1);
    auto tab = a.newTable();
    auto identity = b.execute!Function("return function(x) return x end", "echo");
    static foreach (v; AliasSeq!(f, thread, userData, buffer, tab))
    {
        assertThrown!LuauException(identity.call(v));
        v.release();
    }
    enforce(identity.call!long(9_007_199_254_740_991L) == 9_007_199_254_740_991L);
    assertThrown!LuauException(identity.call(9_007_199_254_740_992UL));
    assertThrown!LuauException(identity.call(double.infinity));
    assertThrown!LuauException(identity.call!bool(1));
    auto vec = identity.call!Vector(Vector(1, 2, 3));
    enforce(vec.x == 1 && vec.z == 3);
    assertThrown!LuauException(identity.call(Vector(float.nan, 0, 0)));
    identity.release();
    auto retained = b.newTable();
    b.close();
    retained.release();
    assertThrown!LuauException(retained.get!int("x"));
    foreach (mode; [false, true])
    {
        auto vm = new VM;
        scope (exit)
            vm.close();
        int calls;
        vm.registerDelegate("tick", () { return ++calls; });
        auto chunk = compile("return tick()", "compiled.luau", CompileOptions(mode));
        auto fn = vm.load(chunk);
        enforce(!calls && chunk.options.releaseProfile == mode);
        GC.collect();
        vm.collect();
        enforce(fn.call!int() == 1);
        fn.release();
        assertThrown!LuauException(compile("local =", "syntax.luau"));
        assertThrown!LuauException(vm.execute!int("return 1,2", "arity"));
    }
}

@ScriptClass(Ownership.hostOwned)
private class OwnerTest
{
    @Expose int value;
}

unittest
{
    import std.exception : enforce, assertThrown;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!(OwnerTest, Sample)();
    auto object = new OwnerTest;
    vm.setGlobal("old", object);
    vm.invalidate(object);
    vm.setGlobal("newObject", new OwnerTest);
    auto useOld = "local ok, err = pcall(function() return old.value end); return ok, tostring(err)";
    enforce(!vm.execute!(Returns!(bool, string))(useOld, "stale")[0]);
    vm.nextId = 1L << double.mant_dig;
    auto fn = vm.execute!Function("return function(obj) return obj.value end", "limit");
    assertThrown!LuauException(fn.call!int(new OwnerTest));
    enforce(vm.stats.objects == 1);
}

private int delegate(int) escapedCallback;
private int applyOne(int delegate(int) callback)
{
    escapedCallback = callback;
    return callback(41);
}

unittest
{
    import std.exception : enforce, assertThrown;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.registerFunction!applyOne("applyOne");
    enforce(vm.execute!int("return applyOne(function(x) return x+1 end)", "callback") == 42);
    assertThrown!LuauException(escapedCallback(0));
    escapedCallback = null;
    enforce(vm.referenceCount == 0);
    assertThrown!LuauException(vm.execute("applyOne(function() error('no') end)", "nestedError"));
    auto call = vm.execute!Function("return function(f) return f(7) end", "callHost");
    scope (exit)
        call.release();
    int offset = 3;
    enforce(call.call!int((int n) => n + offset) == 10);
    vm.collect();
}

@ScriptClass(Ownership.hostOwned)
private class Cycle
{
    Function callback;
    @Expose int value;
}

unittest
{
    import std.exception : enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!Cycle();
    auto cycle = new Cycle;
    vm.setGlobal("cycle", cycle);
    auto baseline = vm.referenceCount;
    cycle.callback = vm.execute!Function(
            "local x = cycle; return function() return x end", "cycle");
    GC.collect();
    vm.collect();
    enforce(cycle.callback.call!Cycle() is cycle && vm.referenceCount == baseline + 1);
    cycle.callback.release();
    vm.invalidate(cycle);
    vm.collect();
    enforce(vm.referenceCount == baseline && vm.stats.objects == 0);
    try
    {
        vm.execute("local function inner() error({}) end; inner()", "trace.luau");
        throw new Exception("Missing script error");
    }
    catch (LuauException ex)
    {
        enforce(ex.diagnostic.trace.canFind("trace.luau:1") && ex.diagnostic.source == "trace.luau");
    }
}

unittest
{
    import std.exception : enforce;

    auto chunk = compile("local t = {}; for i=1,64 do t[i]=newObject() end; return t",
            "object-sweep");
    bool complete;
    foreach (ordinal; 1 .. 1024)
    {
        auto vm = new VM;
        scope (exit)
            vm.close();
        vm.register!Sample();
        vm.registerFunction!createSample("newObject");
        vm.seal();
        auto baseline = vm.referenceCount;
        auto target = mx_attempts(vm.state) + ordinal;
        mx_fail(vm.state, target);
        bool executed;
        try
        {
            auto fn = vm.load(chunk);
            scope (exit)
                fn.release();
            auto result = fn.call!Table();
            result.release();
            executed = true;
        }
        catch (LuauException)
        {
        }
        auto eligible = mx_attempts(vm.state) >= target;
        mx_fail(vm.state, 0);
        vm.collect();
        enforce(vm.stats.objects == 0 && vm.referenceCount == baseline && lua_gettop(vm.state) == 0);
        if (!eligible)
        {
            enforce(executed);
            complete = true;
            break;
        }
    }
    enforce(complete, "Object allocation fault sweep did not reach clean execution");
}

private int positions(Nullable!int first, int required, Nullable!int last, int amount = 4)
{
    return first.get(0) + required + last.get(0) + amount;
}

@ScriptClass(Ownership.scriptOwned)
private class Guarded
{
    @Capability("modify") @Constructor this()
    {
    }

    @Capability("modify") @Expose int level;
    @Capability("modify") @Expose int update()
    {
        return ++level;
    }
    // A principal capability is necessary for writes. The host additionally
    // authorizes the particular resource on each invocation.
    bool locked;
    @Capability("modify") @Expose void setLevel(int value)
    {
        if (locked)
            throw new LuauException(Failure.permission, "Resource locked");
        level = value;
    }
}

unittest
{
    import std.exception : enforce;

    foreach (privileged; [false, true])
    {
        VMOptions options;
        if (privileged)
            options.capabilities = ["modify"];
        auto vm = new VM(options);
        scope (exit)
            vm.close();
        vm.register!Guarded();
        vm.exportType!Guarded("Guarded");
        auto device = new Guarded;
        device.locked = true;
        vm.setGlobal("device", device);
        Declaration manual;
        manual.name = "adjust";
        manual.type = apiType!int();
        manual.kind = MemberKind.function_;
        manual.capability = "modify";
        vm.registerManual(manual, (CallContext c) { c.append(2); });
        vm.registerFunction!positions("positions");
        vm.execute(q{
            assert(positions(nil,1) == 5 and positions(2,1,nil,nil) == 7)
            assert(not pcall(positions, 1))
            assert(not pcall(positions, nil,1,nil,nil,5))
        }, "positions");
        if (privileged)
        {
            vm.execute(q{
                local update = device.update
                assert(update(device) == 1 and adjust() == 2)
                local set = device.setLevel
                assert(not pcall(set,device,7) and device.level == 1)
                assert(not pcall(update,{}))
                assert(Guarded.new().level == 0)
            }, "allowed");
        }
        else
        {
            enforce(!vm.definitions.canFind("update"));
            vm.execute(q{
                assert(Guarded.new == nil and adjust == nil)
                assert(not pcall(function() return device.update end))
                assert(not pcall(function() device.level = 4 end))
                assert(not pcall(function() return device.level end))
                assert(not pcall(rawset, Guarded, "new", function() end))
            }, "denied");
        }
    }
}

unittest
{
    import std.exception : assertThrown, enforce;

    VMOptions options;
    options.limits.copyBytes = 512;
    options.limits.elements = 64;
    options.limits.conversionDepth = 6;
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    auto echo = vm.execute!Function("return function(x) return x end", "echo");
    scope (exit)
        echo.release();
    int[bool] flags = [true: 7, false: 9];
    enforce(echo.call!(int[bool])(flags) == flags);
    enforce(vm.execute!(int[2])("return {3,4}", "length") == [3, 4]);
    assertThrown!LuauException(vm.execute!(int[2])("return {1}", "length"));
    assertThrown!LuauException(vm.execute!(int[][])("local a = {}; a[1]=a; return a", "cycle"));
    assertThrown!LuauException(vm.execute!(int[][])(
            "return {table.create(60,1), table.create(60,1)}", "budget"));
    assertThrown!LuauException(vm.execute!(string[])("return {string.rep('x',513)}", "budget"));
    auto baseline = vm.referenceCount;
    assertThrown!LuauException(vm.execute!(Table[])("return {{},1}", "partial"));
    enforce(vm.referenceCount == baseline);
    enforce(vm.execute!(int[])("return setmetatable({3},{__index=error,__iter=error})",
            "raw") == [3]);
    auto table = vm.newTable();
    scope (exit)
        table.release();
    auto thread = new NativeThread({
        assertThrown!LuauException(vm.execute("error(0)", "wrongThread"));
        assertThrown!LuauException(vm.stats());
        assertThrown!LuauException(vm.load(null));
        assertThrown!LuauException(vm.register!Sample());
        assertThrown!LuauException(table.set("x", 1));
        assertThrown!LuauException(table.retain());
        assertThrown!LuauException(table.release());
        assertThrown!LuauException(echo.call());
        assertThrown!LuauException(vm.collect());
        assertThrown!LuauException(vm.close());
    });
    thread.start();
    thread.join();
    enforce(!table.contains("x"));
}

@ScriptClass(Ownership.hostOwned) private abstract class AbstractMeter
{
    @Expose @Capability("read") abstract int read();
}

@ScriptClass(Ownership.hostOwned) private class DerivedMeter : AbstractMeter
{
    override int read()
    {
        return 42;
    }
}

private class HiddenMeter : DerivedMeter
{
}

unittest
{
    import std.exception : enforce, assertThrown;

    VMOptions options;
    options.capabilities = ["read"];
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    vm.register!(DerivedMeter, AbstractMeter)();
    vm.exportType!AbstractMeter("Meter");
    vm.setGlobal("meter", new DerivedMeter);
    auto read = vm.execute!Function(q{
        assert(Meter.new == nil)
        local read = meter.read
        assert(read(meter) == 42 and not pcall(read,{}))
        return read
    }, "abstract");
    scope (exit)
        read.release();
    AbstractMeter hidden = new HiddenMeter;
    assertThrown!LuauException(read.call!int(hidden));
    auto second = new VM(options);
    scope (exit)
        second.close();
    second.register!(AbstractMeter, DerivedMeter)();
    second.exportType!AbstractMeter("Meter");
    second.setGlobal("meter", new DerivedMeter);
    enforce(vm.dumpApi == second.dumpApi && vm.definitions == second.definitions);
    auto broken = new VM(options);
    scope (exit)
        broken.close();
    broken.register!DerivedMeter();
    assertThrown!LuauException(broken.seal());
    enforce(broken.phase == Phase.closed);
}

unittest
{
    import std.exception : enforce, assertThrown;

    VMOptions options;
    options.limits.nativeBytes = 16384;
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    auto initial = vm.stats.nativeBytes;
    enforce(initial > 0);
    auto reservation = vm.reserveNative(options.limits.nativeBytes - initial);
    assertThrown!LuauException(vm.reserveNative(1));
    enforce(vm.stats.peakNativeBytes == options.limits.nativeBytes);
    reservation.release();
    reservation.release();
    enforce(vm.stats.nativeBytes == initial);
    vm.close();
    reservation.release();
}

unittest
{
    import std.exception : enforce;

    auto chunk = compile(q{
        local function relay(...)
            return result(...)
        end
        local args = table.create(48,"arg")
        assert(not pcall(relay,table.unpack(args)))
        return tostring(select(2,pcall(result,"fail")))
    }, "report.luau");
    bool complete;
    foreach (ordinal; 1 .. 1024)
    {
        auto vm = new VM;
        scope (exit)
            vm.close();
        vm.registerFunction!callbackResult("result");
        auto fn = vm.load(chunk);
        scope (exit)
            fn.release();
        auto base = vm.referenceCount;
        auto target = vm.stats.growthAttempts + ordinal;
        auto before = exits;
        vm.failGrowth(target);
        bool succeeded;
        try
        {
            auto message = fn.call!string();
            succeeded = message == "Native callback failed";
            // The second pcall catches allocation failure while raising the
            // tagged host error. Luau supplies its permanent OOM string.
            enforce(succeeded || (vm.stats.growthAttempts >= target
                    && message == "not enough memory"), message);
        }
        catch (LuauException ex)
        {
            enforce(vm.stats.growthAttempts >= target && (ex.diagnostic.kind == Failure.limit
                    || ex.diagnostic.kind == Failure.runtime), ex.msg);
        }
        bool hit = vm.stats.growthAttempts >= target;
        vm.failGrowth(0);
        enforce(vm.referenceCount == base && lua_gettop(vm.state) == 0 && exits - before <= 1);
        if (!hit)
        {
            enforce(succeeded && exits == before + 1);
            complete = true;
            break;
        }
    }
    enforce(complete, "Error-reporting sweep did not reach clean execution");
}

unittest
{
    import std.exception : enforce, assertThrown;

    auto vm = new VM;
    scope (exit)
        vm.close();
    auto table = vm.execute!Table(q{
        local t = {}
        t[t] = function() return t end
        t[false] = buffer.create(2)
        t.text = coroutine.create(function() end)
        return t
    }, "entries");
    auto baseline = vm.referenceCount;
    auto entries = table.snapshot();
    enforce(entries.length == 3 && vm.referenceCount == baseline + 4);
    foreach (ref item; entries)
        item.release();
    enforce(vm.referenceCount == baseline);
    table.remove(false);
    enforce(!table.contains(false));
    assertThrown!LuauException(table.get!int("text"));
    table.release();
    assertThrown!LuauException(table.snapshot());
}

unittest
{
    import std.exception : enforce, assertThrown;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!OwnerTest();
    auto owners = vm.objectScope();
    scope (exit)
        owners.close();
    vm.registerDelegate("create", () { return owners.adopt(new OwnerTest); });
    vm.registerDelegate("noOwner", delegate OwnerTest() { return new OwnerTest; });
    auto saved = vm.execute!Function(q{
        assert(not pcall(noOwner))
        local value = create()
        value.value = 9
        return function() return value.value end
    }, "host-factory");
    scope (exit)
        saved.release();
    enforce(saved.call!int() == 9 && vm.stats.objects == 1);
    owners.close();
    assertThrown!LuauException(saved.call!int());
    enforce(!vm.stats.objects);
}

@Expose private int specificity(AbstractMeter x)
{
    return 1;
}

@Expose private int specificity(DerivedMeter x)
{
    return 2;
}

unittest
{
    import std.exception : enforce, assertThrown;

    VMOptions options;
    options.capabilities = ["read"];
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    vm.register!(AbstractMeter, DerivedMeter)();
    vm.registerFunction!specificity("specificity");
    vm.setGlobal("derived", new DerivedMeter);
    enforce(vm.execute!int("return specificity(derived)", "specificity") == 2);
    assertThrown!LuauException(vm.execute("specificity({},1)", "extra"));
}

unittest
{
    import std.exception : enforce, assertThrown;
    import std.random : Random, uniform;

    auto vm = new VM;
    scope (exit)
        vm.close();
    auto identity = vm.execute!Function("return function(x) return x end", "tables");
    auto baseline = vm.referenceCount;
    Random rng = Random(1701);
    foreach (i; 0 .. 100)
    {
        auto n = uniform(0, 32, rng);
        auto t = vm.newTable();
        scope (exit)
            t.release();
        int[] expected = new int[n];
        foreach (j, ref x; expected)
        {
            x = uniform(-1000, 1000, rng);
            t.set(j + 1, x);
        }
        enforce(identity.call!(int[])(t) == expected);
        t.set("extra", true);
        assertThrown!LuauException(identity.call!(int[])(t));
        enforce(vm.referenceCount == baseline + 1);
    }
    auto sharedCopy = vm.execute!(int[][])("local a={1};return {a,a}", "shared");
    enforce(sharedCopy == [[1], [1]]);
    sharedCopy[0][0] = 9;
    enforce(sharedCopy[1][0] == 1);
    identity.release();
    enforce(vm.referenceCount == 0);
}

unittest
{
    import std.exception : enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    int[][] rows = [[4]];
    vm.setGlobal("rows", rows);
    rows[0][0] = 9;
    enforce(vm.execute!int(q{
        assert(not pcall(rawset, rows[1], 1, 7))
        assert(not pcall(rawset, rows, 1, {}))
        return rows[1][1]
    }, "configuration") == 4);
}

// Deliberately outside the production marshaller. Public APIs cannot create this tag.
private extern (C) void lua_pushlightuserdatatagged(State*, void*, int) nothrow @nogc;
unittest
{
    import std.exception : enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!DerivedMeter();
    vm.reserve();
    lua_pushlightuserdatatagged(vm.state, null, 0);
    scope (exit)
        lua_settop(vm.state, 0);
    foreach (probe; [
        delegate{ vm.read!DerivedMeter(-1); }, delegate{ vm.read!Value(-1); }
    ])
    {
        try
        {
            probe();
            throw new Exception("Unexpected lightuserdata conversion");
        }
        catch (LuauException ex)
        {
            enforce(ex.diagnostic.kind == Failure.argument
                    || ex.diagnostic.kind == Failure.invalidReference);
        }
    }
}

unittest
{
    import std.exception : enforce, assertThrown;

    VMOptions options;
    options.limits.references = 2;
    options.limits.callbacks = 2;
    options.limits.arguments = 2;
    options.limits.results = 1;
    options.limits.logBytesPerSecond = 3;
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    vm.registerDelegate("two", delegate Returns!(int, int)() {
        return Returns!(int, int)(1, 2);
    });
    assertThrown!LuauException(vm.registerDelegate("extra", delegate void() {}));
    auto table = vm.newTable();
    auto extra = table.retain();
    assertThrown!LuauException(table.retain());
    enforce(vm.referenceCount == 2);
    table.release();
    extra.release();
    vm.execute(q{
        assert(not pcall(two))
        assert(not pcall(print,1,2,3))
        print("abc")
        print("defg")
    }, "quotas");
    enforce(vm.referenceCount == 0 && vm.stats.logBytes == 3
            && vm.stats.logMessages == 1 && vm.stats.logDropped == 1);
}

@ScriptClass(Ownership.hostOwned) private class BufferOwner
{
    @Expose Buffer[] data;
}

unittest
{
    import std.exception : assertThrown, enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!BufferOwner();
    auto holder = new BufferOwner;
    vm.setGlobal("holder", holder);
    auto script = vm.load(compile("holder.data = {buffer.create(3),buffer.create(5)}", "fields"));
    scope (exit)
        script.release();
    auto baseline = vm.referenceCount;
    script.call();
    auto old = holder.data[0];
    auto saved = old.retain();
    scope (exit)
        saved.release();
    holder.data[0] = saved; // host replaces a library-owned slot with an independent retention
    script.call();
    enforce(vm.referenceCount == baseline + 3 && holder.data[1].length == 5);
    assertThrown!LuauException(old.length);
    vm.invalidate(holder);
    enforce(vm.referenceCount == baseline + 1 && saved.length == 3);
    assertThrown!LuauException(holder.data[1].length);
}

unittest
{
    import std.exception : assertThrown, enforce;

    VMOptions options;
    options.limits.objects = 1;
    options.limits.sourceBytes = 40;
    options.limits.depth = 1;
    options.limits.conversionDepth = 3;
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    vm.register!OwnerTest();
    auto objects = vm.objectScope();
    scope (exit)
        objects.close();
    auto first = objects.adopt(new OwnerTest);
    assertThrown!LuauException(objects.adopt(new OwnerTest));
    enforce(vm.stats.objects == 1);
    vm.invalidate(first);
    objects.adopt(new OwnerTest);
    vm.registerDelegate("nested", () { vm.execute("return", "inner"); });
    assertThrown!LuauException(
            vm.execute("local text = 'exceeds the configured chunk size'", "over"));
    assertThrown!LuauException(vm.execute("nested()", "nested"));
    assertThrown!LuauException(vm.execute!(int[][][])("return {{{1}}}", "recursive"));
    enforce(vm.execute!int("return 3", "ok") == 3);
}

unittest
{
    import std.random : Random, uniform;
    import std.exception : assertThrown, enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    auto table = vm.newTable();
    scope (exit)
        table.release();
    Table[32] slots;
    Random rng = Random(991);
    foreach (i; 0 .. 1000)
    {
        auto index = uniform(0, slots.length, rng);
        slots[index].release();
        auto expired = slots[index];
        slots[index] = table.retain();
        assertThrown!LuauException(expired.contains("x"));
        enforce(vm.referenceCount <= slots.length + 1);
    }
    foreach (ref slot; slots)
        slot.release();
    enforce(vm.referenceCount == 1);
}

private string selectedOverload(string secret)
{
    return secret;
}

@Expose private int selectedOverload(int value)
{
    return value;
}

unittest
{
    import std.exception : enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.registerFunction!selectedOverload("selected");
    vm.execute("assert(selected(42) == 42 and not pcall(selected,'hidden'))", "selection");
    enforce(!vm.definitions.canFind("secret"));
}

unittest
{
    import std.exception : enforce, assertThrown;

    VMOptions options;
    options.limits.references = 16;
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    auto other = new VM;
    scope (exit)
        other.close();
    auto foreign = other.newTable();
    scope (exit)
        foreign.release();
    Buffer last;
    auto sharedValue = vm.newBuffer(1);
    scope (exit)
        sharedValue.release();
    vm.registerDelegate("bytes", () {
        last = vm.newBuffer(4);
        return transfer(last);
    });
    vm.registerDelegate("sharedBytes", () => sharedValue);
    vm.registerDelegate("pairsOfBytes", () {
        auto owned = sharedValue.retain();
        return transfer(Returns!(Buffer, Buffer[])(owned, [owned, owned]));
    });
    Declaration manual;
    manual.kind = MemberKind.function_;
    manual.name = "makePair";
    manual.type = ApiType(TypeKind.pack, "", [
        ApiType.record(null), apiType!(int delegate())()
    ]);
    vm.registerManual(manual, (CallContext frame) {
        auto table = vm.newTable();
        scope (failure)
            table.release();
        auto fn = vm.bind(delegate int() { return 42; });
        frame.append(transfer(Returns!(Table, Function)(table, fn)));
    });
    Declaration dynamicResult;
    dynamicResult.name = "dynamicResult";
    dynamicResult.kind = MemberKind.function_;
    dynamicResult.type = ApiType(TypeKind.primitive, "unknown");
    vm.registerManual(dynamicResult, (CallContext frame) {
        frame.append(transfer(Value(vm.newTable())));
    });
    vm.registerDelegate("maybe", () {
        Nullable!(Buffer[string]) optional;
        optional = ["value": vm.newBuffer(3)];
        return transfer(optional);
    });
    manual.name = "invalidPair";
    vm.registerManual(manual, (CallContext frame) {
        frame.append(transfer(Returns!(Buffer, Table)(vm.newBuffer(1), foreign)));
    });
    manual.name = "shortPair";
    vm.registerManual(manual, (CallContext frame) { frame.append(1); });
    vm.collect();
    auto before = vm.stats;
    vm.execute(q{
        for i=1,256 do
            assert(buffer.len(bytes()) == 4 and buffer.len(sharedBytes()) == 1)
            local a, b = pairsOfBytes()
            assert(rawequal(a,b[1]) and rawequal(b[1],b[2]))
            assert(type(dynamicResult()) == "table" and buffer.len(maybe().value) == 3)
            local t,f = makePair()
            assert(type(t) == "table" and f() == 42)
            assert(not pcall(invalidPair))
        end
        assert(not pcall(shortPair))
    }, "transfer");
    vm.collect();
    enforce(vm.referenceCount == before.references
            && vm.stats.callbacks == before.callbacks && vm.stats.nativeBytes == before.nativeBytes);
    assertThrown!LuauException(last.length);
    enforce(sharedValue.length == 1 && !foreign.contains("x"));
}

unittest
{
    import std.exception : enforce, assertThrown;

    VMOptions options;
    options.limits.copyBytes = 32;
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    auto limit = vm.bind(delegate size_t(string a, string b) {
        return a.length + b.length;
    });
    scope (exit)
        limit.release();
    auto inner = vm.bind(delegate size_t(string a) { return a.length; });
    scope (exit)
        inner.release();
    auto nestedBudget = vm.bind((string a) => inner.call!size_t(a));
    scope (exit)
        nestedBudget.release();
    string text = "abcdefghijklmnopqrst";
    try
    {
        limit.call!int(text, text);
        enforce(false);
    }
    catch (LuauException ex)
    {
        enforce(ex.diagnostic.kind == Failure.limit);
    }
    enforce(nestedBudget.call!int(text) == 20);
    Borrowed saved;
    Table expired, kept;
    Declaration d;
    d.kind = MemberKind.function_;
    d.name = "manualTable";
    d.parameters = [Parameter("t", ApiType.record(null))];
    vm.registerManual(d, (CallContext c) {
        saved = c.argument(0);
        expired = saved.read!Table;
        kept = expired.retain();
    });
    vm.execute("manualTable({answer=42})", "borrow");
    assertThrown!LuauException(expired.contains("answer"));
    assertThrown!LuauException(saved.read!Table);
    enforce(kept.get!int("answer") == 42);
    kept.release();
}

unittest
{
    import std.exception : enforce;

    // Sweep through allocation of the result table after the first result is
    // rooted. Every selected failure must unwind the single transfer.
    bool finished;
    foreach (ordinal; 1 .. 128)
    {
        auto vm = new VM;
        scope (exit)
            vm.close();
        auto trial = vm.bind(() {
            auto fresh = vm.newBuffer(7);
            return transfer(Returns!(Buffer, Buffer[])(fresh, [fresh, fresh]));
        });
        scope (exit)
            trial.release();
        auto roots = vm.referenceCount;
        auto target = vm.stats.growthAttempts + ordinal;
        vm.failGrowth(target);
        bool success;
        try
        {
            auto pair = trial.call!(Returns!(Buffer, Buffer[]));
            scope (exit)
                releaseConverted(pair);
            success = true;
        }
        catch (LuauException ex)
        {
            enforce(vm.stats.growthAttempts >= target && (ex.diagnostic.kind == Failure.limit
                    || ex.diagnostic.kind == Failure.runtime), ex.msg);
        }
        bool hit = vm.stats.growthAttempts >= target;
        vm.failGrowth(0);
        enforce(vm.referenceCount == roots && lua_gettop(vm.state) == 0);
        enforce(vm.execute!int("return 42", "recovery") == 42);
        if (!hit)
        {
            enforce(success);
            finished = true;
            break;
        }
    }
    enforce(finished);
}

@ScriptClass(Ownership.hostOwned) @ScriptName("Nominal") private class LeftType
{
}

@ScriptClass(Ownership.hostOwned) @ScriptName("Nominal") private class RightType
{
}

unittest
{
    import std.exception : enforce;

    ApiRegistry registry;
    registry.register!LeftType();
    auto saved = registry.definitions();
    try
    {
        registry.register!RightType();
        enforce(false);
    }
    catch (LuauException ex)
    {
        enforce(ex.msg == "Duplicate type name");
    }
    enforce(registry.definitions() == saved);
    auto vm = new VM;
    scope (exit)
        vm.close();
    foreach (i; 0 .. 24)
    {
        try
        {
            vm.execute("error(string.rep(string.char(255),300))", "bytes");
            enforce(false);
        }
        catch (LuauException ex)
        {
            checkText(ex.msg);
            enforce(ex.diagnostic.kind == Failure.runtime && ex.msg.length <= 3 * 255);
        }
    }
    enforce(vm.execute!int("return 17", "healthy") == 17);
}

@ScriptClass(Ownership.scriptOwned) private final class Reading : NominalObject
{
    VM origin;
    VM bindingVM()
    {
        return origin;
    }

    ulong key;
    double number = 0;
    ulong bindingKey() const nothrow @nogc
    {
        return key;
    }

    string bindingType()
    {
        return "AnalogReading";
    }

    @Expose @Capability("calibrate") int calibrate()
    {
        return 42;
    }
}

unittest
{
    import std.exception : enforce;

    VMOptions options;
    options.limits.objects = 16;
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    vm.register!Reading();
    vm.registerShape!Reading("Reading", "", null);
    Declaration level;
    level.name = "level";
    level.kind = MemberKind.property;
    level.type = apiType!double;
    level.writable = true;
    vm.registerShape!Reading("AnalogReading", "Reading", [
        ManualBinding(level, (c) { c.append(c.argument(0).read!Reading.number); }, (c) {
            c.argument(0).read!Reading.number = c.argument(2).read!double;
        })
    ]);
    Declaration invalid = Declaration("invalid", ApiType.named("AnalogReading"));
    invalid.kind = MemberKind.function_;
    vm.registerNamespace("samples", [
        ManualBinding(invalid, (frame) { frame.append(1); })
    ]);
    auto current = new Reading;
    current.origin = vm;
    current.key = 1;
    vm.setNominalGlobal("reading", current);
    vm.registerDelegate("copyReading", () => current);
    vm.execute("reading.level = 7; assert(({[reading]=true})[copyReading()] and reading.level == 7 and not pcall(function() return reading.calibrate end))",
            "reading");
    vm.execute("local ok,e=pcall(samples.invalid); assert(not ok and string.find(tostring(e),'Invalid nominal result',1,true))",
            "result");
    auto baseline = vm.stats;
    auto read = vm.execute!Function("return function(x) return x.level end", "read");
    scope (exit)
        read.release();
    foreach (i; 2 .. 130)
    {
        auto sample = new Reading;
        sample.origin = vm;
        sample.key = i;
        enforce(!read.call!double(sample));
        vm.collect();
        enforce(vm.registered!Reading(i) is null && vm.stats.objects == baseline.objects);
    }
    enforce(vm.registered!Reading(1) is current);
    vm.invalidate(current);
    enforce(vm.registered!Reading(1) is null && vm.stats.objects == 0);
    auto replacement = new Reading;
    replacement.origin = vm;
    replacement.key = 1;
    auto keep = vm.newTable();
    scope (exit)
        keep.release();
    keep.set("new", replacement);
    vm.collect();
    enforce(vm.registered!Reading(1) is replacement && vm.registeredCount!Reading == 1);
    enforce(vm.registeredValues!Reading == [replacement]);
    vm.execute("assert(not pcall(function() return reading.level end))", "retired");
    enforce(keep.get!Reading("new") is replacement);
}

unittest
{
    import std.exception : enforce;

    bool done;
    foreach (ordinal; 1 .. 128)
    {
        auto vm = new VM;
        scope (exit)
            vm.close();
        auto root = vm.newTable();
        scope (exit)
            root.release();
        auto aliasRef = root.retain();
        scope (exit)
            aliasRef.release();
        enforce(root.sameTable(aliasRef) && !root.hasMetatable);
        auto before = vm.referenceCount;
        size_t target = vm.stats.growthAttempts + ordinal;
        vm.failGrowth(target);
        bool succeeded;
        try
        {
            auto marks = vm.newTable(true);
            scope (exit)
                marks.release();
            marks.set(root, 7);
            enforce(marks.hasMetatable && marks.countUpTo(0) == 0 && marks.countUpTo(2) == 1);
            auto entries = marks.snapshot(1, 0);
            scope (exit)
                foreach (ref entry; entries)
                    entry.release();
            enforce(entries.length == 1);
            succeeded = true;
        }
        catch (LuauException e)
        {
            enforce(e.diagnostic.kind == Failure.limit && vm.stats.growthAttempts >= target, e.msg);
        }
        auto hit = vm.stats.growthAttempts >= target;
        vm.failGrowth(0);
        enforce(vm.referenceCount == before && lua_gettop(vm.state) == 0);
        root.set("ok", 1);
        enforce(root.get!int("ok") == 1);
        if (!hit)
        {
            enforce(succeeded);
            done = true;
            break;
        }
    }
    enforce(done, "Weak table allocation sweep exceeded fixture bound");
}

@ScriptRecord private struct SampleInput
{
    string text;
    Nullable!int scale;
    Nullable!uint limit;
    int[][string] batches;
    ByteString bytes;
}

@ScriptRecord private struct HeldInput
{
    Buffer buffer;
    SampleInput sample;
}

unittest
{
    import std.exception : enforce, assertThrown;

    auto vm = new VM;
    scope (exit)
        vm.close();
    void delegate() empty;
    assertThrown!LuauException(vm.bind(empty));
    vm.registerDelegate("sample", delegate(SampleInput v) { return v; });
    Buffer saved;
    vm.registerDelegate("hold", (HeldInput v) {
        saved = v.buffer;
        return transfer(HeldInput(v.buffer.retain(), v.sample));
    });
    vm.execute(q{
        local s = {text="ok", batches={t={1,2}}, bytes=string.char(255)}
        local result = sample(s)
        assert(table.isfrozen(result) and table.isfrozen(result.batches) and table.isfrozen(result.batches.t))
        assert(result.scale==nil and result.bytes==s.bytes and result.batches.t[2]==2)
        s.scale=4
        assert(sample(s).scale==4)
        local b = buffer.create(4)
        assert(hold({buffer=b, sample=s}).buffer==b)
        for _,bad in {1.2, 1/0, 2^54, false} do
            s.scale=bad
            assert(not pcall(sample,s))
        end
        s.scale=nil
        s.extra=true
        assert(not pcall(sample,s))
        s.extra=nil
        s.text=string.char(255)
        assert(not pcall(sample,s))
        s.text=nil
        assert(not pcall(hold,{buffer=b,sample=s}))
        s.text="ok"
        s.batches.t=s
        assert(not pcall(sample,s))
    }, "records");
    assertThrown!LuauException(saved.read(0, 1));
    enforce(vm.stats.references == 0);
}

@ScriptClass(Ownership.hostOwned) private final class Dial
{
    @Expose int value;
}

@ScriptClass(Ownership.scriptOwned) private final class Ticket
{
    @Expose int number = 7;
}

// Member reads through globals stay dynamic while built-in calls use fast paths.
unittest
{
    import std.exception : enforce;

    foreach (release; [false, true])
    {
        auto vm = new VM;
        scope (exit)
            vm.close();
        vm.register!Dial();
        auto dial = new Dial;
        dial.value = 1;
        vm.setGlobal("dial", dial);
        auto profile = CompileOptions(release);
        auto read = vm.load(compile(q{
            local function current() return dial.value end
            return current
        }, "import", profile));
        auto current = read.call!Function();
        enforce(current.call!int() == 1);
        dial.value = 2;
        enforce(current.call!int() == 2);
        // The host changes state between two reads of one call, also across a coroutine.
        auto turn = vm.bind(() { ++dial.value; });
        enforce(vm.load(compile(q{
            local turn = ...
            local function read() return dial.value end
            local first = read()
            turn()
            local second = read()
            local step = coroutine.wrap(function()
                coroutine.yield(dial.value)
                turn()
                return dial.value
            end)
            return first * 1000 + second * 100 + step() * 10 + step()
        }, "turns", profile)).call!int(turn) == 2334);
        turn.release();
        vm.invalidate(dial);
        enforce(!vm.load(compile("return (pcall(function() return dial.value end))",
                "revoked", profile)).call!bool());
        // A chunk can shadow any global in its own environment, before or after a first read.
        enforce(vm.load(compile(q{
            local function size() return math.abs(-3) end
            local before = size()
            math = { abs = function() return 9 end }
            local after = size()
            local function first(t) for _, v in ipairs(t) do return v end end
            local plain = first({ 4 })
            ipairs = function() return function(_, i) if not i then return 1, 5 end end end
            return before * 100 + after * 10 + plain + first({ 4 }) * 1000
        }, "shadow", profile)).call!int() == 5394);
        enforce(vm.execute!int("return math.abs(-3)", "isolated") == 3);
    }
}

// Upstream leaves these corrections off. See `configure` in the bridge.
unittest
{
    import std.exception : enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    foreach (release; [false, true])
        enforce(vm.load(compile(q{
            local result
            for i = 1, 2 do
                result = if i == 2 then {} else nil
            end
            return type(result)
        }, "conditional", CompileOptions(release))).call!string() == "table" && vm.load(compile(q{
            local field = 2147483647
            assert(not pcall(function() return bit32.extract(1, 2147483647, 1) end))
            assert(not pcall(function() return bit32.extract(1, field, 1) end))
            assert(not pcall(bit32.replace, 1, 1, field, 1))
            return bit32.lshift(1, -2147483648) + bit32.rshift(1, -field - 1)
        }, "overflow", CompileOptions(release))).call!int() == 0);
}

// The coarse clock can postpone a precise reading but never let a script escape.
unittest
{
    import std.exception : collectException, enforce;

    VMOptions options;
    options.limits.deadline = 40.msecs;
    foreach (release; [false, true])
        foreach (source; [
            "while true do end", "for i = 1, math.huge do end",
            "local s = string.rep('a', 60000) while true do s:reverse() end",
            "local function f(n) if n > 0 then f(n - 1) end end while true do f(100) end",
            "while true do pcall(function() while true do end end) end",
            "local co = coroutine.wrap(function() while true do end end) co()",
            "local t = table.create(2000, 1) while true do table.sort(t, function(a, b) return a < b end) end",
    ])
        {
            auto vm = new VM(options);
            scope (exit)
                vm.close();
            auto script = vm.load(compile(source, "endless", CompileOptions(release)));
            immutable start = MonoTime.currTime;
            auto failure = collectException!LuauException(script.call());
            immutable elapsed = MonoTime.currTime - start;
            enforce(failure && failure.diagnostic.kind == Failure.timeout, source);
            enforce(elapsed >= 40.msecs && elapsed < 2000.msecs, source);
            enforce(vm.execute!int("return 1", "recovered") == 1);
        }
}

unittest
{
    import std.array : join;
    import std.exception : enforce;

    VMOptions options;
    options.limits.logMessageBytes = 5;
    options.limits.logMessagesPerSecond = 8;
    string[] logs;
    options.logSink = (line) { logs ~= line; };
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    vm.execute(q{
        print("abcdefgh")
        print("abcdé")
        print("abc", "def")
        print("\xff")
        print("a", 1, true, nil)
        print(string.rep("\x80", 40))
        print()
        print(2 ^ 53 - 1)
        for _ = 1, 100 do print("flood") end
    }, "output");
    enforce(logs == [
        "abcde", "abcd", "abc\td", "<byte", "a\t1\tt", "<byte", "", "90071"
    ]);
    enforce(vm.stats.logMessages == 8 && vm.stats.logDropped == 100);
    options.limits.logMessagesPerSecond = 0;
    auto silent = new VM(options);
    scope (exit)
        silent.close();
    silent.execute("print('hidden')", "silent");
    enforce(logs.length == 8 && silent.stats.logDropped == 1);
    logs = null;
    auto wide = new VM(VMOptions(Limits.init, null, options.logSink));
    scope (exit)
        wide.close();
    wide.execute("print(123456789, 0.1, 1 / 3, 0.1 + 0.2, 1e15, 2 ^ 53, 1e300, -5, 0 / 0, -1 / 0)",
            "numbers");
    enforce(logs == [
        "123456789\t0.1\t0.3333333333333333\t0.30000000000000004\t1000000000000000\t9007199254740992\t1e+300\t-5\tnan\t-inf"
    ], logs[0]);
    logs = null;
    auto spelled = wide.execute!string(q{
        local spelled = {}
        for exponent = -320, 280, 40 do
            for _, digits in { 1, -1 / 3, 1.2345678901234567, 9007199254740991, 0.1 + 0.2, 0, -0 } do
                table.insert(spelled, tostring(digits * 10 ^ exponent))
                print(digits * 10 ^ exponent)
            end
        end
        return table.concat(spelled, "\n")
    }, "spelling");
    enforce(logs.length == 112 && logs.join("\n") == spelled
            && !wide.stats.logDropped, logs.join("\n"));
}

private double turned(double angle = 3.141592653589793, float scale = 0.5, int turns = -2)
{
    return angle * scale * turns;
}

// The reference spells a default with all its digits.
unittest
{
    import std.exception : enforce;

    ApiRegistry registry;
    registry.registerFunction!turned();
    foreach (literal; ["`3.141592653589793`", "`0.5`", "`-2`"])
        enforce(registry.markdown().canFind(literal), literal);
}

// The host sees the cause of a native failure. The script sees that it happened.
unittest
{
    import std.exception : enforce;

    VMOptions options;
    VM vm;
    string[] causes;
    options.nativeErrorSink = (failure) {
        causes ~= failure.msg;
        vm.execute("return 1", "reentry");
    };
    vm = new VM(options);
    scope (exit)
        vm.close();
    vm.registerDelegate("broken", delegate int() {
        throw new Exception("password at /srv/private");
    });
    vm.registerDelegate("rejected", delegate int() {
        throw new LuauException(Failure.argument, "Expected");
    });
    // The boundary carries 255 bytes and never half a character.
    vm.registerDelegate("verbose", delegate int() {
        import std.range : repeat;
        import std.array : join;

        throw new LuauException(Failure.argument, "é".repeat(200).join);
    });
    enforce(vm.execute!string("return tostring(select(2, pcall(verbose)))", "cut").length == 254);
    auto message = vm.execute!string(
            "assert(not pcall(rejected)) return tostring(select(2, pcall(broken)))", "failure");
    enforce(message == "Native callback failed" && causes == [
        "password at /srv/private"
    ]);
    enforce(vm.execute!int("return 1", "after") == 1);
}

// Identities outgrow 32 bits in a long-lived VM.
unittest
{
    import std.exception : enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!(Dial, Ticket)();
    vm.nextId = uint.max;
    vm.nextCallback = uint.max;
    auto dial = new Dial;
    dial.value = 11;
    vm.setGlobal("dial", dial);
    vm.registerDelegate("ticket", delegate Ticket() { return new Ticket; });
    enforce(vm.nextId > uint.max && vm.nextCallback > uint.max);
    enforce(vm.execute!int("local t = ticket() assert(t == t) return dial.value + t.number",
            "wide") == 18);
    enforce(vm.objects.length == 2);
    vm.collect();
    enforce(vm.objects.length == 1 && vm.execute!int("return dial.value", "live") == 11);
}

// Every request arrives exactly once.
unittest
{
    import std.exception : enforce;

    enum producers = 4, requests = 2000;
    auto queue = new CancellationQueue(null);
    NativeThread[] threads;
    foreach (producer; 0 .. producers)
        threads ~= (long base) {
        return new NativeThread({
            foreach (i; 0 .. requests)
            {
                auto token = new Cancellation(queue, base + i);
                token.request();
                token.request();
            }
        });
    }(producer * requests);
    foreach (thread; threads)
        thread.start();
    bool[producers * requests] seen;
    size_t received;
    immutable end = MonoTime.currTime + 20_000.msecs;
    while (received < producers * requests && MonoTime.currTime < end)
        for (auto token = queue.take(); token; token = CancellationQueue.advance(token))
        {
            enforce(token.requested && !seen[token.task]);
            seen[token.task] = true;
            ++received;
        }
    foreach (thread; threads)
        thread.join();
    enforce(received == producers * requests && queue.empty);
}

// No single library call, load or conversion escapes the deadline. Without a check inside it,
// each of these runs for seconds to hours.
unittest
{
    import std.algorithm : cartesianProduct, joiner, map;
    import std.array : array, join;
    import std.conv : to;
    import std.exception : enforce;
    import std.range : chunks, enumerate;

    // Every text made of one part per row has the same hash in Luau, whose hash has no key.
    // The rows stand in the order in which the hash consumes them, from the end of the text.
    static immutable rows = [
        "wMcA5OcAVPcA3jcAwndAVodA5pdA3KfAw0fA3KCBw0CBwnEBVoEB5pEBwMFB5OFB",
        "8T0AYU0AzV0AYt1A8u1Azw1A184AR94A1W5AsY5ARZ5ARw6Asx6A1z6Az87AY97A",
        "viABUjAB8kABUIBBvJBB8LBBMiBBnjBB0lBB0ICBnKCBMLCBidGBHeGBHDHBiEHB",
        "0qDAQrDArsDAk6GAJ7GAkxIAJyIA0zIAJXJAkYJArU1AQV1A0W1Ar42A062AQ72A",
    ];
    auto parts = rows.map!(row => row.chunks(4).map!(part => part.to!string).array).array;
    auto colliding = cartesianProduct(parts[3], parts[2], parts[1], parts[0]).map!(
            text => [text.expand].join).array;
    enforce(colliding.length == 65_536);

    VMOptions options;
    options.limits.deadline = 20.msecs;
    options.limits.copyBytes = 16 << 20;
    static void expectTimeout(string name, scope void delegate() action,
            Duration tolerance = 1000.msecs)
    {
        immutable start = MonoTime.currTime;
        auto failure = Failure.runtime;
        try
            action();
        catch (LuauException error)
            failure = error.diagnostic.kind;
        immutable spent = MonoTime.currTime - start;
        enforce(failure == Failure.timeout && spent < tolerance,
                name ~ ": " ~ failure.to!string ~ " after " ~ spent.toString);
    }

    foreach (script; [
        // A periodic text makes a literal search quadratic.
        q{local text = string.rep("a", 4000000)
          return string.find(text, string.rep("a", 2000000) .. "b" .. string.rep("a", 1000), 1, true)},
        q{local text = string.rep("a", 4000000)
          return string.split(text, string.rep("a", 2000000) .. "b" .. string.rep("a", 1000))},
        "return string.split(texts, ',')",
        // Each comparison reads megabytes, or runs another library function.
        q{local base = string.rep("a", 4000000) local a, b = base .. "x", base .. "y"
          local list = table.create(200000, a) for i = 1, 200000, 2 do list[i] = b end table.sort(list)},
        q{table.sort(table.create(20000, table.create(200000, 1)), table.find)},
        q{local list = table.create(200000, 1)
          local meta = { __lt = table.find } setmetatable(list, meta)
          table.sort(table.create(20000, list))},
        q{local object = setmetatable(table.create(1000000, ""), { __tostring = table.concat })
          return string.format(string.rep("%*", 200), table.unpack(table.create(200, object)))}
    ])
    {
        auto vm = new VM(options);
        scope (exit)
            vm.close();
        vm.setGlobal("texts", colliding.join(","));
        auto fn = vm.load(compile(script, "escape"));
        expectTimeout(script, { fn.call!Value(); });
    }

    auto vm = new VM(options);
    scope (exit)
        vm.close();
    auto chunk = compile("return {" ~ colliding[0 .. 50_000].map!(text => '"' ~ text ~ '"')
            .array.join(",") ~ "}", "constants");
    expectTimeout("load", { vm.load(chunk); });

    // Interning a text that already exists allocates nothing, so only the split itself can stop.
    options.limits.deadline = 60_000.msecs;
    auto patient = new VM(options);
    scope (exit)
        patient.close();
    patient.setGlobal("texts", colliding[0 .. 20_000].join(","));
    auto again = patient.load(compile(`
        local kept = string.split(texts, ",")
        return function() return #string.split(texts, ",") + #kept end
    `, "again")).call!Function();
    patient.restrictExecution(20.msecs);
    expectTimeout("interned", { again.call!int(); }, 250.msecs);

    auto keys = vm.newTable();
    foreach (i; 1 .. 60_001)
        keys.set(collidingKey(i), true);
    expectTimeout("conversion", { keys.snapshot!(long, bool)(); });
    enforce(vm.execute!int("return 1", "alive") == 1);
    // Each conversion has its own time, however long ago the previous one started.
    auto plain = new VM(options);
    scope (exit)
        plain.close();
    plain.restrictExecution(20.msecs);
    plain.setGlobal("numbers", new int[600]);
    foreach (_; 0 .. 2)
    {
        enforce(plain.getGlobal!(int[])("numbers").length == 600);
        NativeThread.sleep(25.msecs);
    }
}

/// A different key below 2^53 for each `index` below 2^21, all in one bucket of an associative
/// array. Druntime picks the bucket from the low half of `(key ^ key >> 13) * constant`.
private long collidingKey(ulong index)
{
    ulong key = index << 32;
    foreach (_; 0 .. 4)
        key = index << 32 | ((key >> 13) & uint.max);
    return key;
}

// The deadline ends the script. A native callback that it interrupts finishes its own work.
unittest
{
    import std.exception : enforce;

    VMOptions options;
    options.limits.deadline = 20.msecs;
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    size_t made;
    auto slow = vm.bind(() {
        NativeThread.sleep(40.msecs);
        foreach (_; 0 .. 8)
        {
            auto buffer = vm.newBuffer(1 << 20);
            made += buffer.length;
            buffer.release();
        }
        return new char[1 << 20].idup;
    });
    auto fn = vm.load(compile(q{
        local slow = ...
        pcall(slow)
        while true do pcall(string.rep, "a", 100000) end
    }, "late"));
    auto failure = Failure.runtime;
    try
        fn.call(slow);
    catch (LuauException error)
        failure = error.diagnostic.kind;
    enforce(made == 8 << 20 && failure == Failure.timeout);
}

// Every library function refuses or survives numbers outside the range of int. The run under
// UBSan gives this test its purpose.
unittest
{
    import std.exception : enforce;

    VMOptions options;
    options.limits.vmBytes = 8 << 20;
    options.limits.deadline = 120_000.msecs;
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    enforce(vm.execute!int(q{
        local calls = 0
        for _, value in { 1e10, -2147483649, 9007199254740992, 1e300, -1 / 0, 0 / 0, 2e19 } do
            local keyed = {}
            pcall(function() keyed[value] = 1 end)
            pcall(function() for i = 1, 40 do keyed["k" .. i] = keyed[value] end end)
            pcall(function() for i = value, value do break end return value // 1 % 3 end)
            for _, library in { string, table, math, bit32, utf8, buffer, vector } :: { any } do
                for name, member in library do
                    if type(member) == "function" then
                        for _, first in { value, "abc", { 1, 2, 3 }, buffer.create(8) } :: { any } do
                            for _, second in { value, "%c", 1, { 4 } } :: { any } do
                                pcall(member, first, second, value)
                                pcall(member, first, second, value, value)
                                pcall(member, first, second, 1, value, value)
                                calls += 3
                            end
                        end
                    end
                end
            end
        end
        return calls
    }, "extremes") > 5000);
}

// The bounded search and split agree with a direct implementation on texts of every shape.
unittest
{
    import std.algorithm : map;
    import std.array : array, split;
    import std.exception : enforce;
    import std.random : Random, uniform;
    import std.range : iota;
    import std.string : indexOf;

    auto vm = new VM;
    scope (exit)
        vm.close();
    auto library = vm.load(compile(q{
        return function(...)
            local first, last = string.find(...)
            return first or 0, last or 0
        end, string.split
    }, "library"));
    auto functions = library.call!(Returns!(Function, Function));
    auto random = Random(11);
    string text(size_t length)
    {
        return iota(length).map!(i => uniform(0, 40, random) ? 'a' : 'b').array.idup;
    }

    foreach (_; 0 .. 400)
    {
        // Large enough to leave the original search in half of the cases.
        auto subject = text(uniform(0, uniform(0, 2, random) ? 60 : 5000, random));
        auto part = uniform(0, 2, random) && subject.length ? subject[uniform(0,
                    $, random) .. $] : text(uniform(0, 600, random));
        immutable start = uniform(-6000, 6000, random);
        auto found = functions[0].call!(Returns!(int, int))(subject, part, start, true);
        auto from = start < 0 ? start + cast(int) subject.length + 1 : start;
        from = from < 1 ? 1 : from;
        immutable expected = from > subject.length + 1 ? -1 : part.length
            ? subject.indexOf(part, from - 1) : from - 1;
        enforce(found == Returns!(int, int)(cast(int) expected + 1, expected < 0
                ? 0 : cast(int)(expected + part.length)));
        auto pieces = functions[1].call!(string[])(subject, part);
        string[] wanted;
        if (part.length)
            wanted = subject.length ? subject.split(part) : [""];
        else
            foreach (i; 0 .. subject.length)
                wanted ~= subject[i .. i + 1];
        enforce(pieces == wanted);
    }
}
