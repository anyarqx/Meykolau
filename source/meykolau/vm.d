module meykolau.vm;

import meykolau.native;
import meykolau.compiler;
import meykolau.schema;
import core.memory : GC;
import core.time : MonoTime;
import core.thread : NativeThread = Thread;
import core.stdc.stdlib : abort;
import std.algorithm : min, canFind;
import std.math : isFinite, trunc;
import std.string : toStringz, fromStringz;
import std.traits;
import std.typecons : Nullable, Tuple, isTuple;
import std.meta : AliasSeq;

import std.sumtype : SumType, match;

alias OpaqueUserdata = Ref!8;
alias Value = SumType!(typeof(null), bool, double, ByteString, Vector, Table,
        Function, OpaqueUserdata, Thread, Buffer);

public import meykolau.schema : Vector, ByteString;

alias Returns(T...) = Tuple!T;
/// Transfer all independent retentions in a single callback result to its destination.
@ResultTransfer struct Transferred(T)
{
    static assert(ownsReferences!T, "Transfer requires a retention-bearing result");
    alias Result = T;
    T value;
}

Transferred!T transfer(T)(T value)
{
    return Transferred!T(value);
}

/// A script-owned representation may supply stable, VM-local keys and sealed logical subtypes.
interface NominalObject
{
    VM bindingVM();
    ulong bindingKey() const nothrow @nogc;
    string bindingType();
}

struct ManualBinding
{
    Declaration declaration;
    void delegate(CallContext) invoke;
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
    import core.time : Duration;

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

    bool wait(Duration timeout)
    {
        require(timeout >= Duration.zero, Failure.argument, "Negative wake timeout");
        return event.wait(timeout);
    }
}

/// Independently owned, one-way cancellation request. Safe to signal from a worker.
final class Cancellation
{
    private shared uint flag, retired;
    package(meykolau) WakeSignal wake;

    package(meykolau) void detach() nothrow @nogc
    {
        import core.atomic : atomicStore;

        atomicStore(retired, 1u);
    }

    private Cancellation notification;

    this()
    {
    }

    package(meykolau) this(Cancellation notification)
    {
        this.notification = notification;
    }

    package(meykolau) bool takeNotice() nothrow @nogc
    {
        import core.atomic : atomicExchange;

        return atomicExchange(&flag, 0u) != 0;
    }

    void request() nothrow @nogc
    {
        import core.atomic : atomicLoad, atomicExchange;

        if (atomicLoad(retired) || atomicExchange(&flag, 1u))
            return;
        auto target = notification ? notification : this;
        if (notification && atomicExchange(&target.flag, 1u))
            return;
        if (target.wake && !atomicLoad(target.retired))
            target.wake.notify();
    }

    bool requested() nothrow @nogc
    {
        import core.atomic : atomicLoad;

        return atomicLoad(flag) != 0;
    }
}

private extern (C) int checkCancellation(void* data) nothrow @nogc
{
    return (cast(Cancellation) data).requested;
}

struct Limits
{
    size_t vmBytes = 32 << 20;
    size_t sourceBytes = 1 << 20;
    size_t copyBytes = 4 << 20;
    uint logMessageBytes = 2048;
    uint logMessagesPerSecond = 128;
    size_t logTotalBytes = 256 << 10;
    int deadlineMillis = 1000;
    uint elements = 65_536;
    uint conversionDepth = 32;
    uint callbacks = 8192;
    uint objects = 4096;
    uint references = 4096;
    uint arguments = 64;
    uint results = 64;
    uint depth = 32;
    size_t nativeBytes = 16 << 20;
}

struct VMStats
{
    size_t currentBytes, peakBytes, growthAttempts, references, objects,
        callbacks, logBytes, logMessages, nativeBytes, peakNativeBytes;
}

struct VMOptions
{
    Limits limits;
    string[] capabilities;
    void delegate(string) logSink;
}

enum Phase
{
    configuring,
    running,
    closing,
    closed
}

private void require(bool ok, Failure failure, string message)
{
    if (!ok)
        throw new LuauException(failure, message);
}

private Failure category(int status, ref Operation op)
{
    if (status == -2)
        return Failure.timeout;
    if (status == -1)
        return Failure.cancelled;
    if (status == 4)
        return Failure.limit;
    if (op.category >= Failure.min && op.category <= Failure.max)
        return cast(Failure) op.category;
    return Failure.runtime;
}

private string messageText(const(char)[] bytes)
{
    foreach (i, char octet; bytes)
        if (!octet)
            return diagnosticText(bytes[0 .. i]);
    return diagnosticText(bytes);
}

package(meykolau) T number(T)(double value)
{
    require(isFinite(value), Failure.argument, "Finite number required");
    static if (isIntegral!T)
    {
        require(value == trunc(value) && value >= T.min && value <= T.max
                && value >= -9007199254740991.0 && value <= 9007199254740991.0,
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

final class VM
{
    private State* state;
    private NativeThread owner;
    private size_t loggedBytes;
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

    private uint loggedMessages;
    private void delegate(string) logSink;
    private Cancellation token;
    private Phase phase_;
    private bool runtimeOwned, inCallback;

    private Limits limits;
    private uint active;
    private uint liveRefs;
    private CallContext frame;
    private struct Conversion
    {
        uint level;
        size_t elements, bytes;
        bool bounded;
        TableAncestor* ancestor;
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
        {
            conversion.elements = limits.elements;
            conversion.bytes = limits.copyBytes;
        }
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
    private Callback[int] callbacks;
    private int nextCallback;
    package(meykolau) ApiRegistry registry;
    private Table[TypeInfo] metatables;
    private bool[TypeInfo] enumerations;
    private int[void* ] identities;
    private Object[int] objects;
    private ObjectScope[int] objectOwners;
    private ReferenceScope[string][int] fieldRoots;
    private size_t[int] wrappers;
    private bool[TypeInfo_Class] scriptOwned;
    private uint[int] leases;
    private Object[ulong][TypeInfo] keyed;
    private ulong[int] registrationKeys;
    private BoundShape[string] shapes;
    private int nextId;

    string definitions()
    {
        check();
        return registry.definitions();
    }

    string moduleStub(string id)
    {
        check();
        return registry.moduleStub(id);
    }

    string editorDocumentation(string identity = "@host")
    {
        check();
        return registry.editorDocumentation(identity);
    }

    string dumpApi()
    {
        check();
        return registry.json();
    }

    string reference()
    {
        check();
        return registry.markdown();
    }

    private bool allowed(string capability)
    {
        return registry.permits(capability);
    }

    this(VMOptions options = VMOptions.init)
    {
        owner = NativeThread.getThis();
        limits = options.limits;
        registry = ApiRegistry(options.capabilities);
        require(limits.deadlineMillis > 0, Failure.configuration,
                "Expected positive execution deadline");
        require(compatible(), Failure.configuration, "Incompatible Luau ABI");
        token = new Cancellation;
        GC.setAttr(cast(void*) token, GC.BlkAttr.NO_MOVE);
        state = mx_open(limits.vmBytes, 0);
        require(state !is null, Failure.limit, "VM initialization failed");
        GC.addRoot(cast(void*) token);
        mx_cancellation(state, &checkCancellation, cast(void*) token, null);
        scope (failure)
            close();
        logSink = options.logSink;
        auto printer = makeClosure(new PrintCallback(this));
        scope (exit)
            printer.release();
        putGlobal("print", printer);
    }

    @property Cancellation cancellation()
    {
        threadCheck();
        return token;
    }

    package(meykolau) void taskCancellation(Cancellation target)
    {
        check();
        if (target)
            GC.setAttr(cast(void*) target, GC.BlkAttr.NO_MOVE);
        mx_cancellation(state, &checkCancellation, cast(void*) token, cast(void*) target);
    }

    private void threadCheck()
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

    private void check()
    {
        threadCheck();
        require(!cleaning, Failure.invalidReference, "VM unavailable during cleanup");
        require(state !is null, Failure.invalidReference, "Closed VM");
        int id;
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
            else if (auto current = id in wrappers)
                if (*current == serial)
                {
                    wrappers.remove(id);
                    if (id !in leases)
                        forget(id);
                }
    }

    package(meykolau) size_t sourceByteLimit()
    {
        return limits.sourceBytes;
    }

    @property VMStats stats()
    {
        check();
        return VMStats(mx_current(state), mx_peak(state), mx_attempts(state), liveRefs,
                objects.length, callbacks.length, loggedBytes, loggedMessages,
                nativeBytes, peakNativeBytes);
    }

    @property Phase phase()
    {
        threadCheck();
        return phase_;
    }

    @property uint referenceCount()
    {
        threadCheck();
        return liveRefs;
    }

    void close()
    {
        threadCheck();
        if (!state)
            return;
        require(!active, Failure.configuration, "Cannot close active VM");
        require(!runtimeOwned, Failure.configuration, "Runtime owns this VM");
        phase_ = Phase.closing;
        token.detach();
        mx_close(state);
        GC.removeRoot(cast(void*) token);
        state = null;
        foreach (cb; callbacks)
            GC.removeRoot(cast(void*) cb);
        callbacks = null;
        logSink = null;
        foreach (scopeOwner; objectOwners)
            scopeOwner.ids = null;
        objectOwners = null;
        foreach (fields; fieldRoots)
            foreach (roots; fields)
                roots.close();
        fieldRoots = null;
        objects = null;
        nativeBytes = 0;
        identities = null;
        keyed = null;
        shapes = null;
        registrationKeys = null;
        wrappers = null;
        leases = null;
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
        Operation op;
        op.code = OpCode.getGlobal;
        op.name = name.toStringz;
        run(op);
        scope (exit)
            lua_settop(state, lua_gettop(state) - 1);
        require(lua_type(state, -1) == 0, Failure.configuration, "Reserved global");
    }

    void seal()
    {
        check();
        if (phase_ == Phase.running)
            return;
        Operation op;
        try
        {
            registry.validate();
            run(op);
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
        auto status = mx_op(state, &op, args);
        if (status)
            throw new LuauException(category(status, op), messageText(op.error));
    }

    version (unittest)
    {
        package(meykolau) size_t growthAttempts()
        {
            return mx_attempts(state);
        }

        package(meykolau) void failGrowth(size_t ordinal)
        {
            mx_fail(state, ordinal);
        }
    }
    private void reserve()
    {
        require(lua_checkstack(state, 1) != 0, Failure.limit, "VM stack limit");
    }

    void registerFunction(alias fn)(string name)
    {
        config(name);
        alias group = FreeFunctions!fn;
        if (!allowed(requiredCapability!(group[0])))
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
        if (!allowed(contract.capability))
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

    ReferenceScope referenceScope()
    {
        check();
        return new ReferenceScope(this);
    }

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
        Operation op;
        op.code = OpCode.retireThread;
        run(op, 2);
    }

    package(meykolau) Function taskErrorHandler()
    {
        Operation op;
        op.code = OpCode.threadError;
        run(op);
        scope (exit)
            lua_settop(state, lua_gettop(state) - 1);
        return read!Function(-1);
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

    package(meykolau) bool permits(string capability)
    {
        return allowed(capability);
    }

    package(meykolau) void ownerCheck()
    {
        check();
    }

    package(meykolau) void install(T)(string name, T value)
    {
        config(name);
        putGlobal(name, value);
    }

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
        require(allowed(requiredCapability!fn), Failure.configuration, "Missing capability");
        return makeClosure(new TypedCallback!fn(this));
    }

    private Function makeClosure(Callback callback)
    {
        auto token = cast(void*) callback;
        GC.setAttr(token, GC.BlkAttr.NO_MOVE);
        require(callbacks.length < limits.callbacks && nextCallback < int.max,
                Failure.limit, "Callback limit");
        auto id = -(++nextCallback);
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
        Operation op;
        op.code = OpCode.closure;
        op.slot = id;
        op.entry = &dispatchCallback;
        op.context = token;
        run(op);
        scope (exit)
            lua_settop(state, lua_gettop(state) - 1);
        return read!Function(-1);
    }

    void register(Types...)() if (Types.length > 1)
    {
        check();
        require(phase_ == Phase.configuring, Failure.configuration, "VM already sealed");
        scope (failure)
            shutdown();
        static foreach (T; Types)
            register!T();
    }

    void register(T)() if (is(T == enum))
    {
        check();
        require(phase_ == Phase.configuring, Failure.configuration, "VM already sealed");
        if (!registry.permitsType!T())
            return;
        registry.register!T();
        enumerations[typeid(T)] = true;
    }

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
                        if (allowed(requiredCapability!member))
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

    void exportType(T)(string name)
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
                    if (allowed(requiredCapability!(group[0])))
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

    void registerOperator(T, alias fn)(string name)
    {
        check();
        require(phase_ == Phase.configuring, Failure.configuration, "VM already sealed");
        if (!allowed(requiredCapability!fn))
            return;
        registry.registerOperator!(T, fn)(name);
        scope (failure)
            shutdown();
        auto f = binding!fn();
        scope (exit)
            f.release();
        metatables[typeid(T)].set(name, f);
    }

    void invalidate(T)(T object) if (is(T == class))
    {
        check();
        auto key = cast(void*) object;
        if (auto id = key in identities)
        {
            forget(*id);
        }
    }

    private void forget(int id)
    {
        if (auto object = id in objects)
        {
            nativeBytes -= typeid(*object).initializer.length;
            if (auto key = id in registrationKeys)
            {
                keyed[typeid(*object)].remove(*key);
                registrationKeys.remove(id);
            }
            identities.remove(cast(void*)*object);
        }
        if (auto scopeOwner = id in objectOwners)
        {
            scopeOwner.ids.remove(id);
            objectOwners.remove(id);
        }
        if (auto fields = id in fieldRoots)
        {
            foreach (roots; *fields)
                roots.close();
            fieldRoots.remove(id);
        }
        objects.remove(id);
        leases.remove(id);
        wrappers.remove(id);
    }

    /// Keep an exported script-owned object alive independently of its userdata.
    ObjectLease lease(T)(T value) if (is(T == class))
    {
        check();
        auto id = cast(void*) value in identities;
        require(id !is null && scriptOwned[typeid(value)],
                Failure.invalidReference, "Expected live script-owned object");
        auto retention = new ObjectLease(this, *id);
        auto count = leases.get(*id, 0u);
        require(count < uint.max, Failure.limit, "Lease limit");
        leases[*id] = count + 1;
        return retention;
    }

    void collect()
    {
        check();
        Operation op;
        op.code = OpCode.collect;
        run(op);
        check();
    }

    private int attach(Object value)
    {
        require(nextId < int.max && objects.length < limits.objects,
                Failure.limit, "Native object limit");
        auto id = ++nextId;
        auto key = cast(void*) value;
        GC.setAttr(key, GC.BlkAttr.NO_MOVE);
        auto bytes = typeid(value).initializer.length;
        chargeNative(bytes);
        scope (failure)
            nativeBytes -= bytes;
        objects[id] = value;
        scope (failure)
            objects.remove(id);
        identities[key] = id;
        return id;
    }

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

    void invalidateRegistered(T)() if (is(T : NominalObject))
    {
        check();
        foreach (obj; keyed.get(typeid(T), null).values)
            invalidate(obj);
    }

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
            if (!allowed(decl.capability))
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
            if (!allowed(d.capability))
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
        if (type.kind == TypeKind.optional && lua_type(state, index) != 0)
            checkNominalResult(type.children[0], index);
        if (type.kind != TypeKind.named || type.name !in shapes)
            return;
        auto registered = mx_object(state, index) in objects;
        auto instance = registered ? cast(NominalObject)*registered : null;
        require(instance && matchesShape(instance, type.name), Failure.argument,
                "Invalid nominal result");
    }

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
        int id;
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
                registrationKeys[id] = nominal.bindingKey;
            }
            created = true;
        }
        scope (failure)
            if (created)
                invalidate(value);
        push(*meta);
        Operation op;
        auto owned = scriptOwned[typeid(value)];
        op.code = owned ? OpCode.scriptObject : OpCode.hostObject;
        op.slot = id;
        run(op, 1);
        if (owned)
            wrappers[id] = op.size;
    }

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
        Operation op;
        op.code = OpCode.setGlobal;
        op.name = name.toStringz;
        exports[name] = true;
        scope (failure)
            exports.remove(name);
        run(op, 1);
    }

    T getGlobal(T)(string name)
    {
        check();
        identifier(name);
        Operation op;
        op.code = OpCode.getGlobal;
        op.name = name.toStringz;
        auto base = lua_gettop(state);
        scope (exit)
            lua_settop(state, base);
        run(op);
        return read!T(-1);
    }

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
        Operation op;
        op.code = OpCode.load;
        op.name = chunk.sourceName.toStringz;
        op.data = chunk.bytes.ptr;
        op.size = chunk.bytes.length;
        run(op);
        control.slot = op.slot;
        control.source = chunk.sourceName;
        liveRefs++;
        return Function(control);
    }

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
        Operation op;
        op.code = OpCode.retain;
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
        auto base = lua_gettop(state);
        scope (exit)
            lua_settop(state, base);
        push(value);
        return read!OpaqueUserdata(-1);
    }

    Table newTable(bool weakKeys = false)
    {
        check();
        Operation op;
        op.code = weakKeys ? OpCode.weakKeys : OpCode.newTable;
        run(op);
        scope (exit)
            lua_settop(state, lua_gettop(state) - 1);
        return read!Table(-1);
    }

    Buffer newBuffer(size_t length)
    {
        check();
        require(length <= limits.copyBytes, Failure.limit, "Buffer size limit");
        Operation op;
        op.code = OpCode.newBuffer;
        op.size = length;
        run(op);
        scope (exit)
            lua_settop(state, lua_gettop(state) - 1);
        return read!Buffer(-1);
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
            {
                auto data = value;
            }
            else
            {
                auto data = cast(string) value.bytes;
            }
            charge(data.length);
            static if (is(T == string))
                checkText(data);
            Operation op;
            op.code = OpCode.pushString;
            op.data = data.ptr;
            op.size = data.length;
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
            Operation op;
            op.code = OpCode.copyValue;
            op.data = cast(const(char)*)&value;
            op.size = T.sizeof;
            op.slot = meta.control.slot;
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
            Operation create;
            create.code = OpCode.newTable;
            run(create);
            static foreach (i, name; FieldNameTuple!T)
            {
                {
                    reserve();
                    lua_pushvalue(state, base + 1);
                    marshal!(frozen, true)(name);
                    marshal!(frozen, true)(value.tupleof[i]);
                    Operation set;
                    set.code = OpCode.rawSet;
                    run(set, 3);
                }
            }
            reserve();
            lua_pushvalue(state, base + 1);
            Operation seal;
            seal.code = OpCode.freeze;
            run(seal, 1);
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
            Operation create;
            create.code = OpCode.newTable;
            run(create);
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
                Operation set;
                set.code = OpCode.rawSet;
                run(set, 3);
            }
            static if (frozen || record)
            {
                reserve();
                lua_pushvalue(state, base + 1);
                Operation seal;
                seal.code = OpCode.freeze;
                run(seal, 1);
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
            case 0:
                return Value(null);
            case 1:
                return Value(read!bool(index));
            case 3:
                return Value(read!double(index));
            case 4:
                return Value(read!Vector(index));
            case 5:
                return Value(read!ByteString(index));
            case 6:
                return Value(read!Table(index));
            case 7:
                return Value(read!Function(index));
            case 8:
                return Value(read!OpaqueUserdata(index));
            case 9:
                return Value(read!Thread(index));
            case 10:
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
            require(tag == 1, Failure.argument, "Expected boolean");
            return lua_toboolean(state, index) != 0;
        }
        else static if ((isIntegral!T && !isSomeChar!T) || is(T == float) || is(T == double))
        {
            require(tag == 3, Failure.argument, "Expected number");
            return number!T(lua_tonumberx(state, index, null));
        }
        else static if (is(T == string) || is(T == ByteString))
        {
            require(tag == 5, Failure.argument, "Expected string");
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
            auto instance = mx_object(state, index) in objects;
            require(instance !is null, Failure.invalidReference, "Invalid native object");
            auto actual = cast(T)*instance;
            require(actual !is null, Failure.argument, "Incorrect native class");
            return actual;
        }
        else static if (is(T == Vector))
        {
            require(tag == 4, Failure.argument, "Expected vector");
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
            if (tag > 0)
                value = read!U(index);
            return value;
        }
        else static if (isArray!T || isAssociativeArray!T || hasUDA!(T, ScriptRecord))
        {
            require(tag == 6, Failure.argument, "Expected table");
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
            reserve();
            lua_pushnil(state);
            while (true)
            {
                reserve();
                lua_pushvalue(state, absolute);
                lua_insert(state, -2);
                Operation next;
                next.code = OpCode.next;
                run(next, 2);
                if (lua_gettop(state) == base)
                    break;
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
                lua_settop(state, base + 1);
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
    private bool[int] ids;
    private this(VM vm)
    {
        owner = vm;
    }

    T adopt(T)(T object) if (is(T == class))
    {
        owner.check();
        require(!closed && object !is null, Failure.invalidReference, "Invalid object scope");
        auto ownership = typeid(object) in owner.scriptOwned;
        require(ownership && !*ownership, Failure.configuration,
                "Expected registered host-owned class");
        auto existing = cast(void*) object in owner.identities;
        auto id = existing ? *existing : owner.attach(object);
        require(id !in owner.objectOwners || owner.objectOwners[id] is this,
                Failure.configuration, "Object already has another owner");
        owner.objectOwners[id] = this;
        ids[id] = true;
        return object;
    }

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

final class NativeReservation
{
    private VM owner;
    private size_t bytes;
    private this(VM vm, size_t bytes)
    {
        owner = vm;
        this.bytes = bytes;
    }

    void release()
    {
        owner.threadCheck();
        if (owner.state)
            owner.nativeBytes -= bytes;
        bytes = 0;
    }
}

final class ObjectLease
{
    private VM owner;
    private int id;
    private this(VM vm, int id)
    {
        owner = vm;
        this.id = id;
    }

    void release()
    {
        owner.threadCheck();
        if (!id)
            return;
        if (auto count = id in owner.leases)
            if (--*count == 0)
            {
                owner.leases.remove(id);
                if (id !in owner.wrappers)
                    owner.forget(id);
            }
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

    Ref!k keep(int k)(Ref!k value)
    {
        owner.check();
        require(!closed && value.vm is owner, Failure.invalidReference, "Invalid reference scope");
        auto refValue = value.retain();
        adopt(refValue.control);
        return refValue;
    }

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

alias Table = Ref!6;
alias Function = Ref!7;
alias Thread = Ref!9;
alias Buffer = Ref!10;

struct Ref(int kind) if (kind >= 6 && kind <= 10)
{
    private Control control;
    private VM vm()
    {
        require(control && control.owner, Failure.invalidReference, "Empty or released reference");
        control.owner.check();
        require(control.slot > 0, Failure.invalidReference, "Released reference");
        return control.owner;
    }

    void release()
    {
        drop(control);
    }

    bool belongsTo(VM owner)
    {
        return vm is owner;
    }

    typeof(this) retain()
    {
        auto owner = vm;
        owner.push(this);
        scope (exit)
            lua_settop(owner.state, lua_gettop(owner.state) - 1);
        return typeof(this)(owner.retainAt(-1));
    }

    static if (kind == 7)
        D asDelegate(D)() if (isDelegate!D)
        {
            auto aliasRef = this;
            ReturnType!D invoke(Parameters!D args)
            {
                return aliasRef.call!(ReturnType!D)(args);
            }

            return &invoke;
        }

    static if (kind == 7)
        T call(T = void, Args...)(Args args)
        {
            auto owner = vm;
            require(owner.active < owner.limits.depth
                    && args.length <= owner.limits.arguments, Failure.limit, "Call limit");
            auto base = lua_gettop(owner.state);
            auto budget = owner.beginBoundary();
            scope (exit)
                owner.conversion = budget;
            owner.active++;
            scope (exit)
                {
                owner.active--;
                lua_settop(owner.state, base);
            }
            owner.push(this);
            foreach (ref arg; args)
                owner.push(arg);
            Operation op;
            long nanoseconds = owner.limits.deadlineMillis * 1_000_000L;
            char[1024] trace;
            char[201] source;
            auto status = mx_call(owner.state, &op, args.length, nanoseconds,
                    trace.ptr, trace.length, source.ptr, source.length);
            if (status)
                {
                auto kind = category(status, op);
                throw new LuauException(kind, messageText(op.error), source[0]
                        ? messageText(source) : control.source, messageText(trace));
            }
            int count = lua_gettop(owner.state) - base;
            require(count <= owner.limits.results, Failure.limit, "Result limit");
            static if (isTuple!T)
                {
                require(count == T.Types.length, Failure.argument, "Return count mismatch");
                T result;
                scope (failure)
                    releaseConverted(result);
                static foreach (i, E; T.Types)
                    result[i] = owner.read!E(base + cast(int) i + 1);
                return result;
            }
            else static if (!is(T == void))
                {
                require(count == 1, Failure.argument, "Expected exactly one result");
                return owner.read!T(-1);
            }
        }

    static if (kind == 8)
    {
        T object(T)() if (is(T : NominalObject))
        {
            auto owner = vm;
            auto base = lua_gettop(owner.state);
            scope (exit)
                lua_settop(owner.state, base);
            owner.push(this);
            return owner.read!T(-1);
        }

        bool tryCopy(T)(out T value) if (hasUDA!(T, ScriptValue))
        {
            static assert(safeValue!T && __traits(isPOD, T));
            auto owner = vm;
            auto meta = typeid(T) in owner.metatables;
            if (!meta)
                return false;
            auto base = lua_gettop(owner.state);
            scope (exit)
                lua_settop(owner.state, base);
            owner.push(this);
            return mx_copyvalue(owner.state, -1, meta.control.slot, &value, T.sizeof) != 0;
        }
    }

    static if (kind == 6)
    {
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

        bool hasMetatable()
        {
            auto owner = vm;
            owner.push(this);
            Operation op;
            op.code = OpCode.tableMeta;
            owner.run(op, 1);
            return op.slot != 0;
        }

        size_t countUpTo(size_t limit)
        {
            auto owner = vm;
            owner.push(this);
            Operation op;
            op.code = OpCode.boundedCount;
            op.size = limit;
            owner.run(op, 1);
            return op.size;
        }

        void freeze()
        {
            auto owner = vm;
            owner.push(this);
            Operation op;
            op.code = OpCode.freeze;
            owner.run(op, 1);
        }

        bool contains(K)(K key)
        {
            auto owner = vm;
            auto budget = owner.beginBoundary();
            scope (exit)
                owner.conversion = budget;
            auto base = lua_gettop(owner.state);
            scope (exit)
                lua_settop(owner.state, base);
            owner.push(this);
            owner.push(key);
            Operation op;
            op.code = OpCode.rawGet;
            owner.run(op, 2);
            return lua_type(owner.state, -1) != 0;
        }

        void remove(K)(K key)
        {
            set(key, Value(null));
        }
        /// Snapshot all raw entries, retaining identity-bearing keys and values.
        /// Each entry owns its references until release or VM close.
        TableEntry[] snapshot()(size_t maxEntries = size_t.max, size_t maxStringBytes = size_t.max)
        {
            auto owner = vm;
            auto budget = owner.beginBoundary();
            scope (exit)
                owner.conversion = budget;
            auto base = lua_gettop(owner.state);
            scope (exit)
                lua_settop(owner.state, base);
            owner.enterConversion();
            scope (exit)
                owner.conversion.level--;
            owner.push(this);
            owner.reserve();
            lua_pushnil(owner.state);
            TableEntry[] entries;
            scope (failure)
                foreach (ref item; entries)
                    item.release();
            while (true)
            {
                owner.reserve();
                lua_pushvalue(owner.state, base + 1);
                lua_insert(owner.state, -2);
                Operation next;
                next.code = OpCode.next;
                owner.run(next, 2);
                if (lua_gettop(owner.state) == base + 1)
                    break;
                require(entries.length < maxEntries, Failure.limit, "Raw table entry limit");
                foreach (index; [-2, -1])
                    if (lua_type(owner.state, index) == 5)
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
                lua_settop(owner.state, base + 2);
            }
            return entries;
        }

        T[K] snapshot(K, T)()
        {
            auto owner = vm;
            auto budget = owner.beginBoundary();
            scope (exit)
                owner.conversion = budget;
            owner.push(this);
            scope (exit)
                lua_settop(owner.state, lua_gettop(owner.state) - 1);
            return owner.read!(T[K])(-1);
        }

        T get(T, K)(K key)
        {
            auto owner = vm;
            auto budget = owner.beginBoundary();
            scope (exit)
                owner.conversion = budget;
            auto base = lua_gettop(owner.state);
            scope (exit)
                lua_settop(owner.state, base);
            owner.push(this);
            owner.push(key);
            Operation op;
            op.code = OpCode.rawGet;
            owner.run(op, 2);
            return owner.read!T(-1);
        }

        void set(K, V)(K key, V value)
        {
            setValue!false(key, value);
        }

        private void setValue(bool frozen, K, V)(K key, V value)
        {
            auto owner = vm;
            auto budget = owner.beginBoundary();
            scope (exit)
                owner.conversion = budget;
            auto base = lua_gettop(owner.state);
            scope (exit)
                lua_settop(owner.state, base);
            owner.push(this);
            owner.push(key);
            owner.marshal!frozen(value);
            Operation op;
            op.code = OpCode.rawSet;
            owner.run(op, 3);
        }
    }
    static if (kind == 10)
    {
        private ubyte[] view()
        {
            auto owner = vm;
            owner.push(this);
            scope (exit)
                lua_settop(owner.state, lua_gettop(owner.state) - 1);
            size_t n;
            auto ptr = cast(ubyte*) lua_tobuffer(owner.state, -1, &n);
            return ptr[0 .. n];
        }

        size_t length()
        {
            return view.length;
        }

        ubyte[] read(size_t offset, size_t count)
        {
            auto data = view;
            require(offset <= data.length && count <= data.length - offset
                    && count <= vm.limits.copyBytes, Failure.argument, "Buffer read bounds");
            return data[offset .. offset + count].dup;
        }

        void write(size_t offset, const(ubyte)[] bytes)
        {
            auto data = view;
            require(offset <= data.length && bytes.length <= data.length - offset
                    && bytes.length <= vm.limits.copyBytes, Failure.argument,
                    "Buffer write bounds");
            data[offset .. offset + bytes.length] = bytes[];
        }

        ubyte[] copyBytes()
        {
            return read(0, length);
        }
    }
}

struct Borrowed
{
    private CallContext frame;
    private int index;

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

    T retain(T)() if (ownsReferences!T)
    {
        require(frame !is null, Failure.invalidReference, "Empty borrowed value");
        frame.check();
        return frame.owner.read!T(index);
    }
}

final class CallContext
{
    private VM owner;
    private ReferenceScope roots;
    private bool open;
    private int count, results;
    private this(VM owner)
    {
        this.owner = owner;
        count = lua_gettop(owner.state);
        require(count <= owner.limits.arguments, Failure.limit, "Argument limit");
        open = true;
    }

    private void check()
    {
        require(owner !is null, Failure.invalidReference, "Expired callback frame");
        owner.threadCheck();
        require(open && owner.frame is this, Failure.invalidReference, "Expired callback frame");
    }

    @property int length()
    {
        check();
        return count;
    }

    Borrowed argument(int index)
    {
        check();
        require(index >= 0 && index < count, Failure.argument, "Argument index out of range");
        return Borrowed(this, index + 1);
    }

    void append(T)(T result)
    {
        check();
        results += owner.publish(result);
        require(results <= owner.limits.results, Failure.limit, "Result limit");
    }
}

private final class PrintCallback : Callback
{
    import core.time : MonoTime;

    private MonoTime start;
    private uint messages;

    this(VM vm)
    {
        owner = vm;
        start = MonoTime.currTime;
    }

    override int invoke()
    {
        import std.conv : to;
        import std.utf : validate;

        owner.effect();
        auto now = MonoTime.currTime;
        if ((now - start).total!"seconds" >= 1)
        {
            start = now;
            messages = 0;
        }
        require(messages < owner.limits.logMessagesPerSecond, Failure.limit, "Log rate limit");
        auto n = lua_gettop(owner.state);
        require(n <= owner.limits.arguments, Failure.limit, "Log argument limit");
        string line;
        foreach (i; 1 .. n + 1)
        {
            string part;
            switch (lua_type(owner.state, i))
            {
            case 0:
                part = "nil";
                break;
            case 1:
                part = lua_toboolean(owner.state, i) ? "true" : "false";
                break;
            case 3:
                part = lua_tonumberx(owner.state, i, null).to!string;
                break;
            case 5:
                size_t size;
                auto data = lua_tolstring(owner.state, i, &size);
                require(size <= owner.limits.logMessageBytes, Failure.limit, "Log message limit");
                part = data[0 .. size].idup;
                try
                {
                    validate(part);
                }
                catch (Exception)
                {
                    part = "<bytes>";
                }
                break;
            default:
                part = "<value>";
                break;
            }
            size_t separator = i > 1 ? 1 : 0;
            require(part.length + separator <= owner.limits.logMessageBytes - line.length,
                    Failure.limit, "Log message limit");
            if (separator)
                line ~= "\t";
            line ~= part;
        }
        require(line.length <= owner.limits.logTotalBytes - owner.loggedBytes,
                Failure.limit, "Log volume limit");
        owner.loggedBytes += line.length;
        owner.loggedMessages++;
        messages++;
        if (owner.logSink)
            owner.logSink(line);
        return 0;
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
        require(owner.allowed(contract.capability), Failure.permission, "Missing capability");
        auto frame = new CallContext(owner);
        owner.frame = frame;
        scope (exit)
        {
            frame.open = false;
            if (frame.roots)
                frame.roots.close();
            frame.roots = null;
            frame.owner = null;
        }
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
                    if (lua_type(owner.state, cast(int) i + 1 + offset) != 5)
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
        require(lua_type(owner.state, 2) == 5, Failure.argument, "Expected member name");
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
                    if (key == publicName!m && owner.allowed(requiredCapability!m))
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
                                auto id = owner.identities[cast(void*) self];
                                auto roots = new ReferenceScope(owner);
                                visitControls(value, &roots.adopt);
                                if (auto previous = publicName!m in owner.fieldRoots.get(id, null))
                                    previous.close();
                                owner.fieldRoots[id][publicName!m] = roots;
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
                    {
                        if (frame.roots)
                            frame.roots.close();
                        frame.roots = null;
                        frame.open = false;
                        frame.owner = null;
                    }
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
            auto tag = i < count ? lua_type(vm.state, index) : 0;
            if (tag == 0)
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
                    if (!obj || !cast(Base)*obj)
                        return -1;
                    for (auto actual = typeid(*obj); actual !is typeid(Base); actual = actual.base)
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
        require(owner.allowed(requiredCapability!fn), Failure.permission, "Missing capability");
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
                    if (count <= i || lua_type(owner.state, i + 1 + offset) == 0)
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
    try
    {
        auto cb = cast(Callback) token;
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
        string source = error ? error.diagnostic.source : "";
        string trace = error ? error.diagnostic.trace : "";
        mx_failure_site(state, source.ptr, source.length, trace.ptr, trace.length);
        string safe = error ? error.msg : "Native callback failed";
        auto n = min(size - 1, safe.length);
        message[0 .. n] = safe[0 .. n];
        message[n] = 0;
        return -1 - cast(int)(error ? error.diagnostic.kind : Failure.nativeFailure);
    }
    catch (Throwable)
    {
        abort();
    }
}

// DUB source dependencies inherit the consumer's -unittest switch.
version (MeykolauTests)  : version (unittest)
{
    private __gshared VM fixture;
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
        import std.conv : to;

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
}

unittest
{
    import std.exception : enforce, assertThrown;
    import std.typecons : nullable;

    VMOptions options;
    options.limits.deadlineMillis = 25;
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

version (unittest)
{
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
        assert(not pcall(rawset, math, "abs", false))
        local obj = setmetatable({}, {__tostring = function() error("unexpected formatter") end})
        print(obj, 7)
        print("ok")
        assert(not pcall(print, "too many"))
        local other = {}
        setmetatable(other,{__index = {ok = true}})
        assert(other.ok)
        localOnly = 1
    }, "sandbox");
    enforce(logs == ["<value>\t7", "ok"]);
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

version (unittest)
{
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
        vm.nextId = int.max;
        auto fn = vm.execute!Function("return function(obj) return obj.value end", "limit");
        assertThrown!LuauException(fn.call!int(new OwnerTest));
        enforce(vm.stats.objects == 1);
    }
}

version (unittest)
{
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
        assertThrown!LuauException(vm.execute("applyOne(function() error('no') end)",
                "nestedError"));
        auto call = vm.execute!Function("return function(f) return f(7) end", "callHost");
        scope (exit)
            call.release();
        int offset = 3;
        enforce(call.call!int((int n) => n + offset) == 10);
        vm.collect();
    }
}

version (unittest)
{
    @ScriptClass(Ownership.hostOwned)
    private class Cycle
    {
        Function callback;
        @Expose int value;
    }

    unittest
    {
        import std.exception : enforce, assertThrown;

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
            enforce(ex.diagnostic.trace.canFind("trace.luau:1")
                    && ex.diagnostic.source == "trace.luau");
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
            enforce(vm.stats.objects == 0 && vm.referenceCount == baseline
                    && lua_gettop(vm.state) == 0);
            if (!eligible)
            {
                enforce(executed);
                complete = true;
                break;
            }
        }
        enforce(complete, "Object allocation fault sweep did not reach clean execution");
    }
}

version (unittest)
{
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
        import std.exception : enforce, assertThrown;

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

version (unittest)
{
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
        auto target = vm.growthAttempts + ordinal;
        auto before = exits;
        vm.failGrowth(target);
        bool succeeded;
        try
        {
            auto message = fn.call!string();
            succeeded = message == "Native callback failed";
            // The second pcall catches allocation failure while raising the
            // tagged host error. Luau supplies its permanent OOM string.
            enforce(succeeded || (vm.growthAttempts >= target
                    && message == "not enough memory"), message);
        }
        catch (LuauException ex)
        {
            enforce(vm.growthAttempts >= target && (ex.diagnostic.kind == Failure.limit
                    || ex.diagnostic.kind == Failure.runtime), ex.msg);
        }
        bool hit = vm.growthAttempts >= target;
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

version (unittest)
{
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

version (unittest)
{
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
            delegate{ vm.read!DerivedMeter(-1); }, delegate{
                vm.read!Value(-1);
            }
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
}
unittest
{
    import std.exception : enforce, assertThrown;

    VMOptions options;
    options.limits.references = 2;
    options.limits.callbacks = 2;
    options.limits.arguments = 2;
    options.limits.results = 1;
    options.limits.logTotalBytes = 3;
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
        assert(not pcall(print,"d"))
    }, "quotas");
    enforce(vm.referenceCount == 0 && vm.stats.logBytes == 3 && vm.stats.logMessages == 1);
}

version (unittest)
{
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
        auto script = vm.load(compile("holder.data = {buffer.create(3),buffer.create(5)}",
                "fields"));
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

version (unittest)
{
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
                && vm.stats.callbacks == before.callbacks
                && vm.stats.nativeBytes == before.nativeBytes);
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
        auto target = vm.growthAttempts + ordinal;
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
            enforce(vm.growthAttempts >= target && (ex.diagnostic.kind == Failure.limit
                    || ex.diagnostic.kind == Failure.runtime), ex.msg);
        }
        bool hit = vm.growthAttempts >= target;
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

version (unittest)
{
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
}

version (unittest)
{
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
            ManualBinding(level, (c) {
                c.append(c.argument(0).read!Reading.number);
            }, (c) {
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
        size_t target = vm.growthAttempts + ordinal;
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
            enforce(e.diagnostic.kind == Failure.limit && vm.growthAttempts >= target, e.msg);
        }
        auto hit = vm.growthAttempts >= target;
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
