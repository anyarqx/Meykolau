module meykolau.vm;

import meykolau.native;
import meykolau.compiler;
import meykolau.schema;
import meykolau.async : Completion, Mailbox, Pending;
import meykolau.limits : Meter, Rate;
import core.memory : GC;
import core.time : Duration, MonoTime, msecs;
import core.thread : Thread;
import core.stdc.stdlib : abort;
import std.algorithm : min, canFind;

import std.string : toStringz, fromStringz;
import std.traits;
import std.typecons : Nullable, Tuple, isTuple;
import std.meta : AliasSeq, anySatisfy, Filter, staticIndexOf, staticMap;

import std.sumtype : match, SumType;

/// A userdata handle whose native type the host has not checked.
alias OpaqueUserdata = Ref!(Tag.userdata);
/// Any Luau value. References inside it are owned handles.
alias Value = SumType!(typeof(null), bool, double, ByteString, Vector, Table,
        Function, OpaqueUserdata, Coroutine, Buffer);

public import meykolau.schema : Vector, ByteString;

/// Several results of one call, as in `fn.call!(Returns!(bool, string))()`.
alias Returns(T...) = Tuple!T;
/// Transfer all independent retentions in a single callback result to its destination.
@ResultTransfer struct Transferred(T)
{
    alias Result = T;
    T value;

    this(T value)
    {
        // Handles name this type in their own signatures, so its body cannot ask what a handle is.
        static assert(ownsReferences!T, "Transfer requires a retention-bearing result");
        this.value = value;
    }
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

/// One type of script objects: a class, a copied value or a shape. All of them share this code.
private final class TypeBinding
{
    string name;
    /// The type that this one extends. An object of this type is one of the base too.
    TypeBinding base;
    TypeInfo representation;
    bool scriptOwned;
    /// Names that are taken, also by members that a missing capability hides.
    bool[string] declared;
    /// Name to method or to the number of a property. Only the bridge and registration see it.
    Table members;
    Table meta;
}

/// A member that scripts read and write without calling it. The object is the first value on the
/// stack, and a new value the third. The metatable admits only objects that have the member.
private abstract class Property
{
    int get(VM vm);

    void set(VM vm)
    {
        throw vm.readOnly(1, vm.memberName(2));
    }
}

/// The registered API of a VM. See `VM.api`.
struct ApiView
{
    private VM vm;

    /// Type definitions for the analyzer.
    string definitions()
    {
        vm.check();
        return vm.registry.definitions();
    }

    /// A typed stand-in for one `@native` module.
    string moduleStub(string id)
    {
        vm.check();
        return vm.registry.moduleStub(id);
    }

    /// Documentation of the globals for luau-lsp, as JSON. The declarations carry every other
    /// description as a comment.
    string editorDocumentation(string identity = "@host")
    {
        vm.check();
        return vm.registry.editorDocumentation(identity);
    }

    /// Everything, as versioned JSON.
    string json()
    {
        vm.check();
        return vm.registry.json();
    }

    /// Everything, as Markdown.
    string markdown()
    {
        vm.check();
        return vm.registry.markdown();
    }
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

/// Coalescing single-consumer event. A post before wait remains signalled. Pass `&signal.notify`
/// as `RuntimeOptions.wake` when the thread of the runtime has nothing else to wait for.
final class WakeSignal
{
    import core.sync.event : Event;

    private Event event;
    this()
    {
        event.initialize(false, false);
        GC.setAttr(cast(void*) this, GC.BlkAttr.NO_MOVE);
    }

    /// Wake the waiting thread, from any thread.
    void notify() nothrow @nogc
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

/// Calls the host from any thread until `close` returns. No call is running or starts after that.
package(meykolau) final class Waker
{
    import core.atomic : atomicLoad, atomicOp;

    private enum uint retired = 1u << 31;
    private void delegate() nothrow @nogc target;
    private shared uint calls;

    this(void delegate() nothrow @nogc target)
    {
        this.target = target;
    }

    void notify() nothrow @nogc
    {
        if (!target)
            return;
        if (!(atomicOp!"+="(calls, 1) & retired))
            target();
        atomicOp!"-="(calls, 1);
    }

    void close()
    {
        atomicOp!"|="(calls, retired);
        while (atomicLoad(calls) != retired)
            Thread.yield();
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
    private Waker wake;

    this(Waker wake)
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

    /// Data copied by one conversion or buffer operation.
    size_t copyBytes = 4 << 20;

    /// Longer `print` output is cut at a character boundary.
    uint logMessageBytes = 2048;
    /// Excess `print` output is discarded and counted. It never fails the script.
    uint logMessagesPerSecond = 128;
    uint logBytesPerSecond = 64 << 10;

    /// Execution time of an outermost call. Nested calls share it.
    Duration deadline = 1000.msecs;
    /// Values copied by one conversion, and how deep they nest. An entry of a table counts twice, for its
    /// key and its value.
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
    /// Receives the original exception of a failed callback or cleanup on the owner thread, unless
    /// `VM.registerException` chose what scripts read. The VM is unavailable meanwhile.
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

/// The result of an internal function that has recorded what its caller waits for.
package(meykolau) struct Suspended
{
}

/// The scheduler as suspending functions see it. A VM without a `Runtime` has none.
package(meykolau) struct Scheduler
{
    Mailbox channel;
    /// Admit an operation of the running task.
    void delegate(Pending) open;
    /// The binding has returned, or thrown.
    void delegate(Pending) opened, withdraw;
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
    const(char)* label;
    auto message = diagnosticText(fromStringz(mx_failure(state, &category, &label)));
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

    return new LuauException(kind, message, diagnosticText(fromStringz(label)), source, trace);
}

/// The chunk of the first `source:line` of a trace.
private string innermostSource(string trace)
{
    import std.string : indexOf, lastIndexOf;

    immutable end = trace.indexOf('\n');
    string frame = end < 0 ? trace : trace[0 .. end];
    // The host can also write a trace of its own.
    immutable colon = frame.lastIndexOf(':');
    return colon < 0 ? frame : frame[0 .. colon];
}

/// The error behind a failed call of the chunk `callee`. `source` is empty unless the error names one.
private LuauException callFailure(State* state, int status, const(char)* source,
        const(char)* trace, string callee)
{
    auto frames = diagnosticText(fromStringz(trace));
    auto origin = diagnosticText(fromStringz(source));
    if (!origin.length)
        origin = frames.length ? innermostSource(frames) : callee;
    return nativeFailure(state, status, origin, frames);
}

package(meykolau) T number(T)(double value)
{
    pragma(inline, true);
    static if (isIntegral!T)
    {
        // The range comes first, because the conversion of a value outside `long` is undefined. NaN is
        // in no range.
        enum long least = T.min < -safeInteger ? -safeInteger : T.min;
        enum long most = T.max > safeInteger ? safeInteger : T.max;
        if (value >= cast(double) least && value <= cast(double) most)
        {
            immutable whole = cast(long) value;
            if (whole == value)
                return cast(T) whole;
        }
        throw unfitNumber!T();
    }
    else
    {
        static if (is(T == float))
            enum double most = float.max;
        else
            enum double most = double.max;
        if (value >= -most && value <= most)
            return cast(T) value;
        throw unfitNumber!T();
    }
}

private LuauException unfitNumber(T)()
{
    import std.conv : to;

    pragma(inline, false);
    static if (isIntegral!T)
    {
        enum least = T.min < -safeInteger ? -safeInteger : T.min;
        enum most = T.max > safeInteger ? safeInteger : T.max;
        enum text = "Expected an integer from " ~ least.to!string ~ " to " ~ most.to!string;
    }
    else
        enum text = "Expected a finite number";
    return new LuauException(Failure.argument, text);
}

/// Receives the members of a native module while `ApiRegistry` describes them.
package(meykolau) struct ModuleBinder(Objects...)
{
    VM vm;
    Table exports;
    Objects objects;

    void functions(group...)(string name)
    {
        publish(name, vm.bindFunctions!group());
    }

    void methods(size_t index, string member, group...)(string name)
    {
        publish(name, vm.bindMethods!(ObjectTarget, Objects[index], member,
                group)(null, objects[index]));
    }

    private void publish(int kind)(string name, Ref!kind member)
    {
        scope (exit)
            member.release();
        exports.set(name, member);
    }

    void namespace(T)(string name)
    {
        static if (is(T == enum))
            immutable known = (typeid(T) in vm.enumerations) !is null;
        else
            immutable known = (typeid(T) in vm.types) !is null;
        if (!known)
            vm.register!T();
        publish(name, vm.namespaceTable!T());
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
    TypeBinding type;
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
    private Thread owner;
    private Limits limits;
    private Phase phase_;
    /// Stops the VM for good, from any thread.
    private Cancellation token;

    // The calls in progress.
    private uint active;
    /// Counts the calls that reached Luau.
    private size_t entries;
    /// Execution limit of the next outermost call.
    private Duration allowance;
    private bool inCallback;
    /// The operation that the running callback has opened. An exception withdraws it.
    private Pending opening;
    /// The frame of the running manual binding. `frames` keeps one for each level of nesting.
    private Frame frame;
    private Frame[] frames;
    private size_t frameDepth;
    private ulong frameSerial;
    private Conversion conversion;
    private Trouble trouble;

    // What the host registered.
    package(meykolau) ApiRegistry registry;
    private bool[string] exports;
    private TypeBinding[TypeInfo] types;
    private TypeBinding[string] shapes;
    private bool[TypeInfo] enumerations;
    private LuauException delegate(Exception)[TypeInfo_Class] converters;
    private Property[] properties;
    /// What the metamethods of every type call. See `access` in the bridge.
    private Function memberAccess;
    /// What the bridge asks `MemberAccess` for.
    private int member;
    /// What `tostring` calls for every type.
    private Function textAccess;
    /// See `registerText`.
    private string delegate(int)[TypeInfo] texts;
    /// Makes the method out of the two callbacks around the function that `resolve` returns.
    private Function methodFactory;

    // What is alive, and the memory that it takes.
    private Callback[long] callbacks;
    private Registration[long] objects;
    private long[void* ] identities;
    private Object[ulong][TypeInfo] keyed;
    private Recent[64] recent;
    private long nextCallback, nextId;
    private uint liveRefs;
    private size_t nativeBytes, peakNativeBytes;
    /// Set by the bridge when the heap limit refuses an allocation. It lives as long as the state.
    private bool* refused;
    /// Before this, a refusal waits. See `relieve`.
    package(meykolau) MonoTime nextRelief;

    // What the runtime controls.
    private bool runtimeOwned;
    package(meykolau) Scheduler scheduler;
    package(meykolau) bool cleaning, deciding, decisionViolation, predicate;
    /// Identity of `json.null`, which lives as long as its module. Null before the first import.
    package(meykolau) const(void)* jsonNull;

    // Output.
    private void delegate(string) logSink;
    private void delegate(Exception) nativeErrorSink;
    private size_t loggedBytes, loggedMessages, droppedMessages;

    /// Open a VM with a sandboxed standard library.
    this(VMOptions options = VMOptions.init)
    {
        owner = Thread.getThis();
        limits = options.limits;
        registry = ApiRegistry(options.capabilities);

        // The bridge adds nanoseconds to a clock reading.
        require(limits.deadline > Duration.zero && limits.deadline <= int.max.msecs,
                Failure.configuration, "Invalid execution deadline");
        require(compatible(), Failure.configuration, "Incompatible Luau ABI");
        restrictExecution();

        token = new Cancellation;
        state = mx_open(limits.vmBytes, 0);
        require(state !is null, Failure.limit, "VM initialization failed");
        refused = mx_refused(state);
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
        foreach (ref Registration entry; objects)
        {
            if (entry.owner)
                entry.owner.ids = null;
            foreach (ReferenceScope roots; entry.fields)
                roots.close();
        }

        callbacks = null;
        objects = null;
        identities = null;
        keyed = null;
        recent = Recent.init;
        types = null;
        shapes = null;
        properties = null;
        frames = null;
        converters = null;
        logSink = null;
        nativeErrorSink = null;
        nativeBytes = 0;
        liveRefs = 0;
        phase_ = Phase.closed;
    }

    package(meykolau) void shutdown()
    {
        requireIdle();
        runtimeOwned = false;
        close();
    }

    // What the VM tells about itself.

    /// Current phase.
    @property Phase phase()
    {
        threadCheck();
        return phase_;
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

    /// Live D handles.
    @property uint referenceCount()
    {
        threadCheck();
        return liveRefs;
    }

    /// What scripts find in this VM, in the forms that tools read.
    @property ApiView api()
    {
        check();
        return ApiView(this);
    }

    /// A token that stops this VM for good, from any thread.
    @property Cancellation cancellation()
    {
        threadCheck();
        return token;
    }

    // Registration, until the first load.

    /// Publish a D function, with its `@Expose` overloads, as a global. The name comes from the
    /// declaration, or from its `@ScriptName`.
    void registerFunction(alias fn)(string name = publicName!(FreeFunctions!fn[0]))
    {
        config(name);
        if (!permits(requiredCapability!(FreeFunctions!fn[0])))
            return;

        registry.registerFunction!fn(name);
        publishGlobal(name, bindFunctions!(FreeFunctions!fn)());
    }

    /// Publish a delegate or a function pointer as a global. Pass `query` if it has no effect. See
    /// `Query`.
    void registerFunction(D)(string name, D handler, bool query = false)
            if (isDelegate!D || isFunctionPointer!D)
    {
        config(name);
        registry.add(describeHandler!D(name, query));
        publishGlobal(name, bind(handler, query));
    }

    /// Publish a function whose signature exists only at run time. The handler reads its arguments and
    /// appends its results through the context.
    void registerFunction(Declaration contract, void delegate(CallContext) handler)
    {
        config(contract.name);
        demand(handler !is null, Failure.configuration, "No handler for " ~ contract.name);
        validateManual(contract);
        if (!permits(contract.capability))
            return;

        registry.add(contract.snapshot());
        publishGlobal(contract.name, makeClosure(new ManualCallback(this,
                contract.snapshot(), handler)));
    }

    /// Publish hand-written functions as a global table.
    void registerNamespace(string name, ManualBinding[] bindings)
    {
        config(name);
        Declaration[] members;
        auto functions = manualTable(bindings, members);
        scope (failure)
            functions.release();
        registry.namespace(name, members);
        publishGlobal(name, functions);
    }

    /// Publish a value as a read-only global. Containers are copied and frozen. A `NominalObject` appears
    /// with the type of its shape.
    void setGlobal(T)(string name, T value)
    {
        static assert(!is(T == Ref!k, int k),
                "Mutable references cannot be global configuration data");
        config(name);
        static if (is(T : NominalObject))
            immutable shaped = value && value.bindingType in shapes;
        else
            enum shaped = false;

        static if (is(T : NominalObject))
        {
            if (shaped)
                registry.add(Declaration(name, ApiType.named(value.bindingType)));
        }
        if (!shaped)
            registry.global!T(name);
        scope (failure)
            shutdown();
        putGlobal!true(name, value);
    }

    /// Register several types in order.
    void register(Types...)() if (Types.length > 1)
    {
        configuring(Types.stringof);
        scope (failure)
            shutdown();
        static foreach (T; Types)
            register!T();
    }

    /// Register an enum. Its members cross the boundary as strings.
    void register(T)() if (is(T == enum))
    {
        configuring(publicName!T);
        if (!registry.permitsType!T())
            return;
        registry.register!T();
        enumerations[typeid(T)] = true;
    }

    /// Register a `@ScriptClass` or `@ScriptValue`. Bases come first.
    void register(T)() if (!is(T == enum))
    {
        enum unsafe = kindOf!T == Kind.copied ? obstacle!(T, Way.declared)() : null;
        static assert(!unsafe.length, unsafe);
        configuring(publicName!T);
        if (!registry.permitsType!T())
            return;
        identifier(publicName!T);
        demand(typeid(T) !in types, Failure.configuration, "Duplicate class " ~ publicName!T);
        scope (failure)
            shutdown();

        auto type = new TypeBinding;
        type.name = publicName!T;
        type.representation = typeid(T);
        type.scriptOwned = ownershipOf!T == Ownership.scriptOwned;
        type.members = newTable();
        static foreach (name; ExposedMembers!T)
            addMember!(T, name)(type);
        type.meta = typeMeta(type.name, type.members);
        types[typeid(T)] = type;
        registry.register!T();
    }

    /// Publish the constructors and static functions of a registered type, or the members of an
    /// enum, as a global table.
    void exportType(T)(string name = publicName!T)
    {
        config(name);
        if (!registry.permitsType!T())
            return;

        registry.exportType!T(name);
        publishGlobal(name, namespaceTable!T());
    }

    /// Define an arithmetic or comparison metamethod of a `@ScriptValue`.
    void registerOperator(T, alias fn)(string name)
    {
        configuring(publicName!T ~ "." ~ name);
        if (!permits(requiredCapability!fn))
            return;
        registry.registerOperator!(T, fn)(name);
        scope (failure)
            shutdown();
        auto f = bindFunctions!fn();
        scope (exit)
            f.release();
        types[typeid(T)].meta.set(name, f);
    }

    /// Choose what `tostring` and `print` show for a registered class or `@ScriptValue`, and for every
    /// shape over that class. Without this they show the name of the type. `describe` cannot use the VM.
    void registerText(T)(string delegate(T) describe)
            if (kindOf!T == Kind.object || kindOf!T == Kind.copied)
    {
        configuring(publicName!T);
        demand(describe !is null && typeid(T) in types && typeid(T) !in texts,
                Failure.configuration, "Expected one text for the registered type " ~ publicName!T);
        texts[typeid(T)] = (int index) => describe(read!T(index));
    }

    /// Narrow the declared types of a registered method, for a schema that exists only at run time.
    /// `edit` changes the types of the parameters and of the result, or lists alternatives in
    /// `overloads`. Only the declaration changes. The method still receives every value that its D
    /// signature admits and has to check it.
    void refine(string type, string method, scope void delegate(ref Declaration) edit)
    {
        configuring(type ~ "." ~ method);
        demand(edit !is null, Failure.argument, "No edit for " ~ type ~ "." ~ method);
        registry.refine(type, method, edit);
    }

    /// Define a script type over a class that is registered already. The one with the name of the class
    /// itself comes first and has no base, and every other extends a shape.
    ///
    /// The `@Expose` methods of `objects` become its members. Their first parameter, after a
    /// `Completion`, is the object that the script uses, and signatures leave it out. A method with
    /// `@property` is a property. `bindings` holds members that are known only at run time.
    void registerShape(T, Objects...)(string name, string base,
            ManualBinding[] bindings, Objects objects) if (is(T : NominalObject))
    {
        configuring(name);
        identifier(name);
        demand(name !in shapes, Failure.configuration, "Duplicate shape " ~ name);
        demand(typeid(T) in types && types[typeid(T)].scriptOwned, Failure.configuration,
                "Shape " ~ name ~ " needs the registered script-owned class " ~ publicName!T);
        immutable root = name == publicName!T;
        demand(!root || !base.length, Failure.configuration,
                "Shape " ~ name ~ " is the first of its class and has no base");
        demand(root || (base in shapes && shapes[base].representation == typeid(T)),
                Failure.configuration, base.length
                ? "Shape " ~ name ~ " extends " ~ base ~ ", which is not a shape of " ~ publicName!T
                : "Shape " ~ name ~ " needs a base");
        scope (failure)
            shutdown();

        TypeBinding type;
        if (root)
            type = types[typeid(T)];
        else
        {
            type = new TypeBinding;
            type.name = name;
            type.base = shapes[base];
            type.representation = typeid(T);
            type.scriptOwned = true;
            type.declared = type.base.declared.dup;
            push(type.base.members);
            run(OpCode.clone, 1);
            type.members = take!Table();
        }

        ClassSchema schema;
        schema.name = name;
        schema.base = base;
        schema.ownership = Ownership.scriptOwned;
        foreach (binding; bindings)
            addManual(type, schema, binding);
        static foreach (i, Members; Objects)
        {
            demand(objects[i]!is null, Failure.argument,
                    "Shape " ~ name ~ " expects an object of " ~ Members.stringof);
            addMembers!T(type, schema, objects[i]);
        }

        if (root)
            registry.extendClass(name, schema.members);
        else
        {
            type.meta = typeMeta(type.name, type.members);
            registry.add(schema);
        }
        shapes[name] = type;
    }

    /// Choose the error that scripts receive for exceptions of `E` and of its subclasses. The closest
    /// registered class of an exception decides. Null keeps the generic message and passes the
    /// exception to `VMOptions.nativeErrorSink`. `convert` runs on the owner thread and cannot use the
    /// VM. Scripts read its text, so choose it for them.
    void registerException(E : Exception)(LuauException delegate(E) convert)
    {
        static assert(!is(E == LuauException), "Scripts already receive a LuauException");
        configuring(E.stringof);
        demand(convert !is null, Failure.argument, "No converter for " ~ E.stringof);
        demand(typeid(E) !in converters, Failure.configuration,
                "Duplicate exception class " ~ E.stringof);
        converters[typeid(E)] = (Exception failure) => convert(cast(E) failure);
    }

    /// End registration. The first load does it.
    package(meykolau) void seal()
    {
        check();
        if (phase_ == Phase.running)
            return;

        try
        {
            registry.validate();
            linkBases();
            run(OpCode.seal);
        }
        catch (LuauException ex)
        {
            shutdown();
            throw ex;
        }
        phase_ = Phase.running;
    }

    // Scripts and values.

    /// Instantiate a chunk in an environment of its own.
    Function load(Chunk chunk)
    {
        check();
        require(chunk !is null, Failure.argument, "Expected compiled chunk");
        seal();
        return insist(() => loadChunk(chunk));
    }

    /// Compile, load and call once.
    T execute(T = void)(string source, string sourceName,
            CompileOptions options = CompileOptions.init)
    {
        check();
        auto fn = load(compile(source, sourceName, options));
        scope (exit)
            fn.release();
        return fn.call!T();
    }

    /// Turn a delegate or a function pointer into a Luau function without publishing it.
    Function bind(D)(D dg, bool query = false)
            if (isDelegate!D || isFunctionPointer!D)
    {
        return bindWatched(dg, query, null);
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

    /// Return an independently owned reference to the registered immutable copy.
    OpaqueUserdata copyValue(T)(T value)
            if (hasUDA!(T, ScriptValue) || is(T : NominalObject))
    {
        check();
        push(value);
        return take!OpaqueUserdata();
    }

    /// Create an owner for several handles.
    ReferenceScope referenceScope()
    {
        check();
        return new ReferenceScope(this);
    }

    // Objects of the host.

    /// Create an owner for host objects.
    ObjectScope objectScope()
    {
        check();
        return new ObjectScope(this);
    }

    /// Keep an exported script-owned object alive independently of its userdata.
    ObjectLease lease(T)(T value) if (is(T == class))
    {
        check();
        auto id = cast(void*) value in identities;
        Registration* entry = id ? *id in objects : null;
        require(entry && entry.type.scriptOwned, Failure.invalidReference,
                "Expected live script-owned object");
        auto retention = new ObjectLease(this, *id);
        require(entry.leases < uint.max, Failure.limit, "Lease limit");
        ++entry.leases;
        return retention;
    }

    /// Revoke a published object. Every wrapper that scripts still hold becomes invalid.
    void invalidate(T)(T object) if (is(T == class))
    {
        check();
        if (auto id = cast(void*) object in identities)
            forget(*id);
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
        Object[ulong] index = keyed.get(typeid(T), null);
        T[] snapshot = new T[index.length];
        size_t i;
        foreach (value; index.byValue)
            snapshot[i++] = cast(T) value;
        return snapshot;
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

    /// Run a full Luau garbage collection.
    void collect()
    {
        sheltered({ run(OpCode.collect); });
        check();
    }

    // Admission, and what the runtime asks for.

    package(meykolau) void threadCheck()
    {
        require(owner is Thread.getThis(), Failure.invalidReference, "Wrong VM thread");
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
        {
            if (id < 0)
                dropCallback(id);
            else
                dropWrapper(id, serial);
        }
    }

    /// Luau collected the function of a callback.
    private void dropCallback(long id)
    {
        auto entry = id in callbacks;
        if (!entry)
            return;

        Callback callback = *entry;
        nativeBytes -= callback.bodyBytes;
        GC.removeRoot(cast(void*) callback);
        callbacks.remove(id);
        if (callback.collected)
            callback.collected();
    }

    /// Luau collected a wrapper of an object. A newer one has another serial.
    private void dropWrapper(long id, size_t serial)
    {
        Registration* entry = id in objects;
        if (!entry || entry.wrapper != serial)
            return;

        entry.wrapper = 0;
        if (!entry.leases)
            forget(id);
    }

    package(meykolau) void requireIdle()
    {
        threadCheck();
        require(!active && !cleaning, Failure.configuration, "Native call in progress");
    }

    package(meykolau) bool idle()
    {
        threadCheck();
        return !active;
    }

    package(meykolau) void claim()
    {
        check();
        runtimeOwned = true;
    }

    package(meykolau) void effect()
    {
        if (!deciding)
            return;
        decisionViolation = true;
        throw new LuauException(Failure.permission, "Mutation unavailable during decision");
    }

    package(meykolau) bool permits(string capability) const
    {
        return registry.permits(capability);
    }

    /// Tighten the execution limit until the next change. The default lifts the restriction.
    package(meykolau) void restrictExecution(Duration limit = Duration.max)
    {
        allowance = min(limit, limits.deadline);
    }

    package(meykolau) void taskCancellation(Cancellation target)
    {
        check();
        mx_cancellation(state, &token.state, target ? &target.state : null);
    }

    package(meykolau) void concealModule(string id)
    {
        registry.concealModule(id);
    }

    package(meykolau) string caller()
    {
        check();
        auto p = mx_caller(state);
        require(p !is null, Failure.runtime, "No script module caller");
        return fromStringz(p).idup;
    }

    package(meykolau) void install(T)(string name, T value)
    {
        config(name);
        putGlobal(name, value);
    }

    package(meykolau) Function taskErrorHandler()
    {
        run(OpCode.threadError);
        return take!Function();
    }

    /// Whether the coroutine that runs the current callback is the one of a task.
    package(meykolau) bool managedThread(Table executors)
    {
        auto base = lua_gettop(state);
        scope (exit)
            lua_settop(state, base);
        push(executors);
        auto op = Operation(code: OpCode.managedThread);
        run(op, 1);
        return op.slot != 0;
    }

    /// The coroutine that runs the current callback.
    package(meykolau) const(void)* runningThread()
    {
        return inCallback && lua_isyieldable(state) ? state : null;
    }

    /// Run host code that ends something, on the stack that is kept for it. Neither a cancellation nor a
    /// deadline stops it. A function of the Luau libraries called here must not allocate.
    package(meykolau) void sheltered(scope void delegate() work)
    {
        check();
        auto outer = state;
        state = mx_reserve(outer);
        immutable nested = mx_shelter(state, true);
        scope (exit)
        {
            mx_shelter(state, nested);
            state = outer;
        }
        work();
    }

    /// End a task that did not end by itself: its executor, or the one that is `running` if the task
    /// never waited, and the status that its handle shows, which `job` leads to. It retains nothing
    /// and does not depend on free memory.
    package(meykolau) void retire(Table executors, Coroutine executor,
            bool running, Table job, const(char)* status)
    {
        static int slot(int kind)(Ref!kind value)
        {
            return value == Ref!kind.init ? 0 : value.control.slot;
        }

        check();
        if (auto failure = mx_retire(state, slot(executors), slot(executor),
                running, slot(job), status))
            throw nativeFailure(mx_reserve(state), failure);
    }

    /// Collect after a refusal, so that the garbage of one script does not starve the others. A script
    /// that keeps the heap full causes a refusal in every step, so the collections take at most about a
    /// tenth of the time.
    package(meykolau) void relieve()
    {
        pragma(inline, true);
        if (*refused)
            relieveNow();
    }

    private void relieveNow()
    {
        immutable start = MonoTime.currTime;
        if (start < nextRelief)
            return;
        *refused = false;
        collect();
        immutable end = MonoTime.currTime;
        nextRelief = end + 9 * (end - start);
    }

    /// Do work of an idle host, and once more after a collection if the heap was full. What ends up in
    /// the heap can be garbage, and no step may run that would collect it.
    package(meykolau) T insist(T)(scope T delegate() work)
    {
        immutable pending = *refused;
        *refused = false;
        scope (exit)
            *refused |= pending;

        try
            return work();
        catch (LuauException failure)
        {
            if (!*refused || active || failure.diagnostic.kind != Failure.limit)
                throw failure;
            collect();
            *refused = false;
        }
        return work();
    }

    version (MeykolauTests) package(meykolau) void failGrowth(size_t ordinal)
    {
        mx_fail(state, ordinal);
    }

    // Failures of the host.

    /// What a script may know about a failure of the host.
    package(meykolau) LuauException explain(Exception failure)
    {
        if (auto known = cast(LuauException) failure)
            return known;
        if (auto translated = translate(failure))
            return translated;
        reportNative(failure);
        return new LuauException(Failure.nativeFailure, "Native callback failed");
    }

    private LuauException translate(Exception failure)
    {
        immutable outer = cleaning;
        cleaning = true;
        scope (exit)
            cleaning = outer;
        try
        {
            for (auto type = typeid(failure); type; type = type.base)
                if (auto convert = type in converters)
                    return (*convert)(failure);
        }
        catch (Exception)
        { /* The original is worth more than a defect of its conversion. */ }
        return null;
    }

    /// Give the host the original failure. The caller only transports a safe summary.
    package(meykolau) void reportNative(Exception failure)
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

    // Details of the registration.

    /// Registration ends with the first load.
    package(meykolau) void configuring(string what)
    {
        check();
        demand(phase_ == Phase.configuring, Failure.configuration,
                "The VM is sealed. Register " ~ what ~ " before the first load");
    }

    private void config(string name)
    {
        configuring(name);
        identifier(name);
        demand(name !in exports, Failure.configuration, "Duplicate global " ~ name);
        auto op = Operation(code: OpCode.getGlobal, name: name.toStringz);
        run(op);
        scope (exit)
            pop();
        demand(lua_type(state, -1) == Tag.nil, Failure.configuration, "Reserved global " ~ name);
    }

    /// Give a described value to scripts. The VM cannot continue without it.
    private void publishGlobal(int kind)(string name, Ref!kind value)
    {
        scope (exit)
            value.release();
        scope (failure)
            shutdown();
        putGlobal(name, value);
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

    /// Bind one member of a class or of a copied value.
    private void addMember(T, string name)(TypeBinding type)
    {
        alias Origin = MemberOwner!(T, name);
        alias member = Member!(Origin, name);
        enum key = publicName!member;
        reserveMember(type, key);
        static if (!isSomeFunction!member && hasUDA!(typeof(member), EventBinding))
        {
            demand(runtimeOwned, Failure.configuration,
                    publicName!T ~ "." ~ key ~ " needs a Runtime");
            registry.events = true;
        }

        if (!permits(requiredCapability!member))
            return;
        static if (!isSomeFunction!member || isProperty!member)
            addProperty(type, key, new MemberProperty!(T, name));
        else static if (!isStaticMember!member)
            addMethod(type, key, bindMethods!(MethodTarget, T, name,
                    Methods!(Origin, name))(type));
    }

    /// Take a name that scripts read on the objects of a type.
    private void reserveMember(TypeBinding type, string name)
    {
        identifier(name);
        demand(name.length < 2 || name[0 .. 2] != "__", Failure.configuration,
                "Reserved member name " ~ type.name ~ "." ~ name);
        type.declared[name] = true;
    }

    private void addProperty(TypeBinding type, string name, Property property)
    {
        properties ~= property;
        type.members.set(name, properties.length);
    }

    private void addMethod(TypeBinding type, string name, Function method)
    {
        scope (exit)
            method.release();
        type.members.set(name, method);
    }

    /// The metatable of a type. `typeof` says its name to a script.
    private Table typeMeta(string name, Table members)
    {
        if (memberAccess == Function.init)
            memberAccess = makeClosure(new MemberAccess(this));
        if (textAccess == Function.init)
            textAccess = makeClosure(new TextAccess(this));
        push(members);
        push(memberAccess);
        push(textAccess);
        auto op = Operation(code: OpCode.typeMeta, name: name.toStringz);
        run(op, 3);
        return take!Table();
    }

    /// Classes can be registered in any order, so their bases are known only now.
    private void linkBases()
    {
        foreach (TypeBinding type; types)
            if (auto info = cast(TypeInfo_Class) type.representation)
                for (auto above = info.base; above && !type.base; above = above.base)
                    if (auto found = above in types)
                        type.base = *found;
    }

    private Table namespaceTable(T)()
    {
        auto members = newTable();
        scope (failure)
            members.release();

        static if (is(T == enum))
        {
            foreach (i, value; EnumMembers!T)
                members.set(__traits(allMembers, T)[i], value);
        }
        else
        {
            static foreach (key; __traits(derivedMembers, T))
            {
                static if (ExportGroup!(T, key).length)
                    addExport!(T, ExportGroup!(T, key))(members);
            }
        }

        members.freeze();
        return members;
    }

    /// Add the overloads of a constructor or of a static function.
    private void addExport(T, overloads...)(Table members)
    {
        if (!permits(requiredCapability!(overloads[0])))
            return;

        static if (__traits(identifier, overloads[0]) == "__ctor")
        {
            alias TargetOf(alias fn) = ConstructorTarget!(T, fn);
            staticMap!(TargetOf, overloads) targets;
            auto fn = bindTargets(null, targets);
        }
        else
            auto fn = bindFunctions!overloads();
        scope (exit)
            fn.release();
        members.set(exportName!(overloads[0]), fn);
    }

    package(meykolau) Table manualTable(ManualBinding[] bindings, ref Declaration[] members)
    {
        auto ns = newTable();
        scope (failure)
            ns.release();

        foreach (ManualBinding b; bindings)
        {
            auto decl = b.declaration.snapshot();
            identifier(decl.name);
            validateManual(decl);
            demand(decl.callable && b.invoke && !ns.contains(decl.name),
                    Failure.configuration, "Invalid or duplicate function " ~ decl.name);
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

    /// Describe a member of a shape and report whether this VM shows it.
    private bool declare(TypeBinding type, ref ClassSchema schema, Declaration declaration)
    {
        demand(declaration.name !in type.declared, Failure.configuration,
                "Duplicate member " ~ type.name ~ "." ~ declaration.name);
        reserveMember(type, declaration.name);
        if (!permits(declaration.capability))
            return false;
        declaration.declaredBy = type.name;
        schema.members ~= declaration;
        return true;
    }

    private void addManual(TypeBinding type, ref ClassSchema schema, ManualBinding binding)
    {
        auto d = binding.declaration.snapshot();
        demand(binding.invoke !is null, Failure.configuration,
                "No handler for " ~ type.name ~ "." ~ d.name);
        demand(d.writable == (binding.write !is null), Failure.configuration,
                type.name ~ "." ~ d.name ~ (d.writable
                    ? " is writable and has no write handler"
                    : " has a write handler and is not writable"));
        if (d.callable)
        {
            validateManual(d);
            d.kind = MemberKind.method;
        }
        if (!declare(type, schema, d))
            return;

        if (!d.callable)
            addProperty(type, d.name, new ManualProperty(d, binding.invoke, binding.write));
        else if (binding.finish)
            addMethod(type, d.name, delegatedMethod(type, d, binding));
        else
            addMethod(type, d.name, makeClosure(new ManualCallback(this, d, binding.invoke, type)));
    }

    /// A method that a script function implements. The host chooses it and checks its results.
    private Function delegatedMethod(TypeBinding type, Declaration d, ManualBinding binding)
    {
        demand(!d.overloads.length && !d.suspends, Failure.configuration,
                type.name ~ "." ~ d.name
                ~ " has a finish handler, so it needs one signature and cannot suspend");
        auto resolving = d;
        resolving.type = ApiType(TypeKind.primitive, "function");
        auto finishing = d;
        finishing.parameters = null;
        foreach (part; d.type.kind == TypeKind.pack ? d.type.children : [d.type])
            finishing.parameters ~= Parameter("result", part);

        auto resolve = makeClosure(new ManualCallback(this, resolving, binding.invoke, type));
        scope (exit)
            resolve.release();
        auto finish = makeClosure(new ManualCallback(this, finishing, binding.finish, type));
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
        return methodFactory.call!Function(resolve, finish);
    }

    private void addMembers(T, Members)(TypeBinding type, ref ClassSchema schema, Members object)
    {
        static assert(is(Members == class), "Members of a shape are the methods of an object");
        enum exposed(string name) = ShapeMember!(Members, name).length != 0;
        alias names = Filter!(exposed, __traits(allMembers, Members));
        static assert(names.length, Members.stringof ~ " has no @Expose method");

        static foreach (name; names)
        {
            {
                alias group = ShapeMember!(Members, name);
                auto d = describeShapeMember!(T, Members, name)();
                if (declare(type, schema, d))
                {
                    static if (isProperty!(group[0]))
                        addProperty(type, d.name, new ObjectProperty!(T, Members, name)(object));
                    else
                        addMethod(type, d.name, bindMethods!(ShapeTarget,
                                Members, name, group)(type, object));
                }
            }
        }
    }

    // Callbacks.

    /// `collected` runs on the owner thread when no script and no handle can reach the function
    /// anymore. It runs inside `check`, so it only records the fact.
    package(meykolau) Function bindWatched(D)(D handler, bool query,
            void delegate() nothrow collected)
    {
        enum reason = signatureObstacle!(D, false)();
        static assert(!reason.length, reason);
        check();
        require(handler !is null, Failure.argument, "Expected callable delegate");
        auto callback = new TypedCallback!(HandlerTarget!D)(this, HandlerTarget!D(handler, query));
        callback.collected = collected;
        return makeClosure(callback);
    }

    /// Bind a function for the Luau libraries. Its errors do not name arguments, because the script did
    /// not write that call.
    package(meykolau) Function bindInternal(D)(D handler, bool query = false)
    {
        check();
        return makeClosure(new TypedCallback!(HandlerTarget!D)(this,
                HandlerTarget!D(handler, query, true)));
    }

    /// Bind the overloads of a function that needs no object.
    private Function bindFunctions(overloads...)()
    {
        require(permits(requiredCapability!(overloads[0])),
                Failure.configuration, "Missing capability");
        staticMap!(FunctionTarget, overloads) targets;
        return bindTargets(null, targets);
    }

    /// Bind the overloads of a method. `Target` tells how scripts call it, and `object` is what the host
    /// supplies for that.
    private Function bindMethods(alias Target, T, string name, overloads...)(
            TypeBinding type, T object = T.init)
    {
        alias TargetOf(alias fn) = Target!(T, name, fn);
        staticMap!(TargetOf, overloads) targets;
        static if (is(typeof(targets[0].object)))
        {
            foreach (ref target; targets)
                target.object = object;
        }
        return bindTargets(type, targets);
    }

    private Function bindTargets(Targets...)(TypeBinding type, Targets targets)
    {
        static if (Targets.length == 1)
            return makeClosure(new TypedCallback!Targets(this, targets, type));
        else
            return makeClosure(new OverloadGroup!Targets(this, targets, type));
    }

    private Function makeClosure(Callback callback)
    {
        require(!callback.suspends || scheduler.channel, Failure.configuration,
                "A suspending function needs a Runtime");
        require(callbacks.length < limits.callbacks, Failure.limit, "Callback limit");
        immutable id = -identity(nextCallback);
        immutable bytes = callback.bodyBytes;
        chargeNative(bytes);
        scope (failure)
            nativeBytes -= bytes;

        // The bridge knows the callback by its address.
        auto token = cast(void*) callback;
        GC.setAttr(token, GC.BlkAttr.NO_MOVE);
        callbacks[id] = callback;
        GC.addRoot(token);
        scope (failure)
        {
            GC.removeRoot(token);
            callbacks.remove(id);
        }

        auto op = Operation(code: OpCode.closure, context: token, entry: &dispatchCallback, id: id);
        op.slot = callback.suspends;
        run(op);
        return take!Function();
    }

    /// Run a callback. If it throws, nobody waits for the operation that it has opened.
    private int run(Callback callback)
    {
        auto outer = opening;
        opening = null;
        scope (exit)
            opening = outer;
        scope (failure)
            withdraw();

        return callback.invoke();
    }

    private void withdraw()
    {
        if (opening)
            scheduler.withdraw(opening);
    }

    /// Leave the caller waiting for the completion that `begin` prepares.
    private int suspend(T)(scope void delegate(Completion!T) begin)
    {
        auto operation = new Completion!T(scheduler.channel);
        scheduler.open(operation);
        opening = operation;
        begin(operation);
        scheduler.opened(operation);
        return suspended;
    }

    private CallContext enterFrame()
    {
        if (frameDepth == frames.length)
            frames ~= new Frame(this);
        Frame entered = frames[frameDepth++];
        entered.serial = ++frameSerial;
        entered.count = lua_gettop(state);
        entered.results = entered.offset = 0;
        entered.waits = false;
        entered.contract = null;
        entered.written = null;
        frame = entered;
        return CallContext(entered, entered.serial);
    }

    /// Revoke the context and the borrowed references that it handed out.
    private void leaveFrame()
    {
        Frame left = frames[--frameDepth];
        left.serial = 0;
        frame = null;
        if (left.roots)
        {
            left.roots.close();
            left.roots.closed = false;
        }
    }

    // Objects by identity.

    /// Entries that were looked up last, by the low bits of their identity. Identities are never reused.
    private struct Recent
    {
        long id;
        Registration* entry;
    }

    /// The live registration of an object, or null.
    private Registration* find(long id)
    {
        Recent* slot = &recent[id % recent.length];
        if (slot.id == id)
            return slot.entry;
        auto entry = id in objects;
        if (entry)
            *slot = Recent(id, entry);
        return entry;
    }

    private long attach(Object value, TypeBinding type)
    {
        require(objects.length < limits.objects, Failure.limit, "Native object limit");
        auto id = identity(nextId);
        auto key = cast(void*) value;
        GC.setAttr(key, GC.BlkAttr.NO_MOVE);
        auto bytes = typeid(value).initializer.length;
        chargeNative(bytes);
        scope (failure)
            nativeBytes -= bytes;
        objects[id] = Registration(value, type);
        scope (failure)
            objects.remove(id);
        identities[key] = id;
        return id;
    }

    private void forget(long id)
    {
        auto entry = id in objects;
        if (!entry)
            return;

        Registration retired = *entry;
        objects.remove(id);
        if (recent[id % recent.length].id == id)
            recent[id % recent.length] = Recent.init;
        identities.remove(cast(void*) retired.instance);
        nativeBytes -= typeid(retired.instance).initializer.length;

        if (!retired.nominalKey.isNull)
            keyed[typeid(retired.instance)].remove(retired.nominalKey.get);
        if (retired.owner)
            retired.owner.dropped(id);
        foreach (ReferenceScope roots; retired.fields)
            roots.close();
    }

    /// The entry of the object at `index`, if it is a `type` or extends it.
    private Registration* instance(int index, const TypeBinding type)
    {
        auto entry = find(mx_object(state, index));
        if (!entry)
            return null;

        for (const(TypeBinding)* at = &entry.type; *at !is null; at = &at.base)
        {
            if (*at is type)
                return entry;
        }
        return null;
    }

    private void pushObject(T)(T value)
    {
        require(value !is null, Failure.argument, "Expected native object");
        auto known = cast(void*) value in identities;
        if (!known)
            known = cast(void*) existing(value) in identities;
        immutable id = known ? *known : publishNew(value);
        auto entry = find(id);
        if (entry.type.scriptOwned)
            return pushOwned(id, entry);

        scope (failure)
        {
            if (!known)
                forget(id);
        }
        push(entry.type.meta);
        auto op = Operation(code: OpCode.hostObject, id: id);
        run(op, 1);
    }

    /// Luau can collect the last wrapper of the object at any step here. The retention keeps the object
    /// until the new wrapper exists, and lets it end if that fails.
    private void pushOwned(long id, Registration* entry)
    {
        ++entry.leases;
        scope (exit)
            endLease(id, entry);

        push(entry.type.meta);
        auto op = Operation(code: OpCode.scriptObject, id: id);
        run(op, 1);
        entry.wrapper = op.size;
    }

    /// Give back one retention. An object without another one or a wrapper ends.
    private void endLease(long id, Registration* entry)
    {
        if (--entry.leases == 0 && !entry.wrapper)
            forget(id);
    }

    /// The object that stands for `value` in this VM: itself, or the live one with its nominal key.
    private Object existing(Object value)
    {
        NominalObject nominal = shapes.length ? cast(NominalObject) value : null;
        if (!nominal)
            return value;

        require(nominal.bindingVM is this, Failure.invalidReference, "Foreign nominal object");
        auto live = keyed.get(typeid(value), null).get(nominal.bindingKey, null);
        if (!live)
            return value;

        auto type = nominal.bindingType in shapes;
        require(type && objects[identities[cast(void*) live]].type is *type,
                Failure.invalidReference, "Conflicting nominal key");
        return live;
    }

    private long publishNew(Object value)
    {
        auto found = typeid(value) in types;
        demand(found !is null, Failure.configuration, "Unregistered class " ~ typeid(value).name);
        TypeBinding type = *found;

        auto nominal = cast(NominalObject) value;
        if (nominal)
        {
            require(nominal.bindingVM is this, Failure.invalidReference, "Foreign nominal object");
            TypeBinding* shape = nominal.bindingType in shapes;
            demand(shape && shape.representation == typeid(value),
                    Failure.invalidReference, "Unregistered shape " ~ nominal.bindingType);
            type = *shape;
        }

        demand(!inCallback || type.scriptOwned, Failure.configuration,
                "Adopt the " ~ type.name ~ " into an ObjectScope before a callback returns it");
        immutable id = attach(value, type);
        if (nominal)
        {
            keyed[typeid(value)][nominal.bindingKey] = value;
            objects[id].nominalKey = nominal.bindingKey;
        }
        return id;
    }

    private void chargeNative(size_t bytes)
    {
        require(bytes <= limits.nativeBytes - nativeBytes, Failure.limit, "Native byte limit");
        nativeBytes += bytes;
        if (peakNativeBytes < nativeBytes)
            peakNativeBytes = nativeBytes;
    }

    // What messages call things.

    /// The type behind a userdata, or null for a revoked object. No metamethod runs.
    private TypeBinding typeAt(int index)
    {
        if (auto entry = find(mx_object(state, index)))
            return entry.type;
        if (immutable slot = mx_copytype(state, index))
            foreach (TypeBinding type; types)
                if (type.meta.control.slot == slot)
                    return type;
        return null;
    }

    private string typeName(int index)
    {
        TypeBinding type = typeAt(index);
        return type ? type.name : "userdata";
    }

    /// What `registerText` chose for a userdata, or the name of its type.
    private string textOf(int index)
    {
        for (TypeBinding type = typeAt(index); type; type = type.base)
            if (auto text = type.representation in texts)
                return (*text)(index);
        return typeName(index);
    }

    /// A member name that a script wrote, for an error message.
    private string memberName(int index)
    {
        size_t length;
        if (lua_type(state, index) != Tag.string)
            return "with this key";
        return diagnosticText(clip(lua_tolstring(state, index, &length)[0 .. length], 64));
    }

    /// See `suggestion`. A member that a missing capability hides stays secret.
    private string suggestMember(TypeBinding type, string wrong)
    {
        string[] names;
        try
            foreach (string name; type.declared.byKey)
                if (type.members.contains(name))
                    names ~= name;
                    catch (LuauException)
                        return "";
        return suggestion(wrong, names);
    }

    private LuauException readOnly(int object, string member)
    {
        return new LuauException(Failure.argument, typeName(object) ~ "." ~ member ~ " is read-only");
    }

    /// The object that a script passed before the arguments of `method`.
    private T receiver(T)(TypeBinding type, string method)
    {
        static if (is(T == class))
        {
            if (auto entry = instance(1, type))
                return cast(T) cast(void*) entry.instance;
        }
        else
        {
            if (admits!T(1))
                return read!T(1);
        }
        throw misplaced(type, method);
    }

    private LuauException misplaced(const TypeBinding type, string method)
    {
        immutable id = mx_object(state, 1);
        if (id && id !in objects)
            return new LuauException(Failure.invalidReference, "Invalid native object");
        return new LuauException(Failure.argument, type.name ~ "." ~ method ~ (
                "AEIOU".canFind(type.name[0]) ? " needs an " : " needs a ")
                ~ type.name ~ " before the arguments. Call it with a colon");
    }

    // Results of manual bindings.

    /// What a manual binding promises to return.
    private struct NominalResult
    {
        TypeBinding type;
        bool optional;
    }

    private NominalResult[] nominalResults(const ApiType type)
    {
        NominalResult one(const ApiType part)
        {
            if (part.kind == TypeKind.optional)
                return NominalResult(one(part.children[0]).type, true);
            auto shape = part.kind == TypeKind.named ? part.name in shapes : null;
            return NominalResult(shape ? *shape : null);
        }

        NominalResult[] results;
        if (type.kind == TypeKind.pack)
            foreach (ref part; type.children)
                results ~= one(part);
        else
            results ~= one(type);
        return results;
    }

    // Nominal results can be verified from the same registered types used by dispatch.
    // Structural table contents and function behavior remain the manual adapter's contract.
    private void checkResults(const NominalResult[] expected)
    {
        immutable first = lua_gettop(state) - cast(int) expected.length + 1;
        foreach (i, const(NominalResult) result; expected)
            if (result.type && !(result.optional && lua_type(state, first + cast(int) i) == Tag.nil))
                require(instance(first + cast(int) i, result.type) !is null,
                        Failure.argument, "Invalid nominal result");
    }

    // Operations of the bridge.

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

    private void reserve(int slots = 1)
    {
        require(lua_checkstack(state, slots) != 0, Failure.limit, "VM stack limit");
    }

    private void pushAgain(int index)
    {
        reserve();
        lua_pushvalue(state, index);
    }

    /// Push the first entry at or after the position `at` and return the position that follows
    /// it, or push nothing and return -1. The table must not change meanwhile.
    private int nextEntry(int table, int at)
    {
        pragma(inline, true);
        if (++conversion.entries % 256 == 0)
            conversion.checkTime(allowance);
        reserve(2);
        return lua_rawiter(state, table, at);
    }

    /// The text at `index`, or null for any other value. It belongs to the VM.
    private const(char)[] textAt(int index)
    {
        pragma(inline, true);
        if (lua_type(state, index) != Tag.string)
            return null;
        size_t length;
        auto data = lua_tolstring(state, index, &length);
        return data[0 .. length];
    }

    // Handles.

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

    private Control newControl()
    {
        require(liveRefs < limits.references, Failure.limit, "Reference limit");
        return new Control(this);
    }

    private Control retainAt(int index)
    {
        return retainAt(index, newControl());
    }

    private Control retainAt(int index, Control control)
    {
        reserve();
        lua_pushvalue(state, index);
        auto op = Operation(code: OpCode.retain);
        run(op, 1);
        control.slot = op.slot;
        liveRefs++;
        return control;
    }

    // The budget of a conversion.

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

    /// Charge several values at once.
    private void chargeAll(size_t values, size_t bytes)
    {
        require(values <= conversion.elements && bytes <= conversion.bytes,
                Failure.limit, "Conversion budget");
        conversion.elements -= values;
        conversion.bytes -= bytes;
    }

    private void chargeTable(size_t length, size_t stride)
    {
        require(length <= conversion.bytes / stride
                && length <= conversion.elements, Failure.limit, "Table copy budget");
        conversion.bytes -= length * stride;
    }

    // Values that go to a script.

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

    /// Convert `value` and leave it on the stack.
    private void push(T)(T value)
    {
        static assert(!obstacle!(T, Way.output)().length, obstacle!(T, Way.output)());
        marshal!false(value);
    }

    /// Convert a value or a part of one. The tables of a `frozen` copy and those inside a `record` are
    /// read-only.
    private void marshal(bool frozen, bool record = false, T)(T value)
    {
        enterConversion();
        scope (exit)
            conversion.level--;
        charge(0);
        reserve();

        enum kind = kindOf!T;
        static if (kind == Kind.nil)
            lua_pushnil(state);
        else static if (kind == Kind.boolean)
            lua_pushboolean(state, value);
        else static if (kind == Kind.number)
            pushNumber(value);
        else static if (kind == Kind.text)
            pushText(value);
        else static if (kind == Kind.bytes)
            pushBytes(cast(const(char)[]) value.bytes);
        else static if (kind == Kind.vector)
            lua_pushvector(state, number!float(value.x),
                    number!float(value.y), number!float(value.z));
        else static if (kind == Kind.enumeration)
            marshal!(frozen, record)(labelOf(value));
        else static if (kind == Kind.codec)
            marshal!(frozen, record)(encoded(value));
        else static if (kind == Kind.any || kind == Kind.union_)
            value.match!(variant => marshal!(frozen, record)(variant));
        else static if (kind == Kind.optional)
            marshalOptional!(frozen, record)(value);
        else static if (kind == Kind.copied)
            pushCopied(value);
        else static if (kind == Kind.object)
            pushObject(value);
        else static if (kind == Kind.record)
            marshalRecord!frozen(value);
        else static if (kind == Kind.map)
            marshalMap!(frozen, record)(value);
        else static if (kind == Kind.list)
            marshalList!(frozen, record)(value);
        else static if (kind == Kind.callable)
            pushOnce(bind(value));
        else static if (kind == Kind.signal)
            pushObserver(value);
        else static if (kind == Kind.handle)
        {
            static assert(!frozen, "Mutable references cannot be global configuration data");
            pushHandle(value);
        }
        else
            static assert(false, "Unsupported Luau output: " ~ T.stringof);
    }

    private void pushNumber(T)(T value)
    {
        pragma(inline, true);
        number!(Unqual!T)(cast(double) value);
        lua_pushnumber(state, cast(double) value);
    }

    private void pushText(const(char)[] text)
    {
        charge(text.length);
        checkText(text);
        pushString(text);
    }

    private void pushBytes(const(char)[] data)
    {
        charge(data.length);
        pushString(data);
    }

    private void pushString(const(char)[] data)
    {
        auto op = Operation(code: OpCode.pushString, data: data.ptr, size: data.length);
        run(op);
    }

    /// The name of a member of a registered enum.
    private string labelOf(T)(T value)
    {
        requireRegistered!T();
        foreach (i, member; EnumMembers!T)
        {
            if (value == member)
                return __traits(allMembers, T)[i];
        }
        throw new LuauException(Failure.argument, "Unknown enum value");
    }

    private void requireRegistered(T)()
    {
        demand((typeid(Unqual!T) in enumerations) !is null,
                Failure.configuration, "Unregistered enum " ~ publicName!T);
    }

    private static WireOf!T encoded(T)(T value)
    {
        return CodecOf!T.encode(value);
    }

    private void marshalOptional(bool frozen, bool record, T)(T value)
    {
        if (value.isNull)
            lua_pushnil(state);
        else
            marshal!(frozen, record)(value.get);
    }

    /// Copy a `@ScriptValue` into a userdata.
    private void pushCopied(T)(T value)
    {
        TypeBinding* type = typeid(Unqual!T) in types;
        demand(type !is null, Failure.configuration, "Unregistered value " ~ publicName!T);
        push(type.meta);
        auto op = Operation(code: OpCode.copyValue, slot: type.meta.control.slot);
        op.data = cast(const(char)*)&value;
        op.size = T.sizeof;
        run(op, 1);
    }

    private void pushObserver(T)(T signal)
    {
        require(runtimeOwned && signal !is null, Failure.configuration, "Invalid signal observer");
        pushOnce(signal.observer());
    }

    private void pushHandle(int kind)(Ref!kind handle)
    {
        require(handle.vm is this, Failure.invalidReference, "Foreign VM reference");
        mx_getref(state, handle.control.slot);
    }

    /// Leave only the stack with a hold on the value.
    private void pushOnce(int kind)(Ref!kind handle)
    {
        scope (exit)
            handle.release();
        push(handle);
    }

    private void marshalRecord(bool frozen, T)(T value)
    {
        immutable base = lua_gettop(state);
        scope (failure)
            lua_settop(state, base);

        alias layout = RecordLayout!(Unqual!T);
        charge(T.sizeof);
        chargeAll(layout.names, layout.bytes);
        foreach (ref field; value.tupleof)
            marshal!(frozen, true)(field);

        auto op = Operation(code: OpCode.record, size: layout.fields.length);
        op.data = cast(const(char)*) layout.fields.ptr;
        run(op, cast(int) value.tupleof.length);
    }

    /// Values that one operation of the bridge moves into a table.
    private enum size_t batch = 128;

    private void marshalMap(bool frozen, bool record, T)(T value)
    {
        chargeTable(value.length, KeyType!T.sizeof + ValueType!T.sizeof);
        immutable base = lua_gettop(state);
        scope (failure)
            lua_settop(state, base);

        enum readOnly = frozen || record;
        auto op = Operation(code: OpCode.newTable, size: value.length);
        run(op);
        size_t pending = value.length;
        int waiting;
        foreach (key, ref item; value)
        {
            if (!waiting)
                pushAgain(base + 1);
            marshal!(frozen, record)(key);
            marshal!(frozen, record)(item);
            waiting += 2;
            --pending;
            if (waiting < batch && pending)
                continue;

            op = Operation(code: OpCode.fillPairs, id: readOnly && !pending);
            run(op, 1 + waiting);
            waiting = 0;
        }

        if (readOnly && !value.length)
        {
            pushAgain(base + 1);
            run(OpCode.freeze, 1);
        }
    }

    private void marshalList(bool frozen, bool record, T)(T value)
    {
        chargeTable(value.length, ItemOf!T.sizeof);
        // The positions count too.
        chargeAll(value.length, 0);
        immutable base = lua_gettop(state);
        scope (failure)
            lua_settop(state, base);

        size_t done;
        do
        {
            immutable count = min(batch, value.length - done);
            immutable last = done + count == value.length;
            auto op = Operation(code: done ? OpCode.fill : OpCode.list, size: value.length);
            op.id = (frozen || record) && last;
            op.slot = cast(int) done;
            if (done)
                pushAgain(base + 1);
            pushItems!(frozen, record)(value[done .. done + count]);
            run(op, cast(int) count + (done != 0));
            done += count;
        }
        while (done < value.length);
    }

    private void pushItems(bool frozen, bool record, E)(scope E[] items)
    {
        static if (kindOf!E == Kind.number)
        {
            // Numbers need no protection, so their checks are made together.
            enterConversion();
            scope (exit)
                conversion.level--;
            chargeAll(items.length, 0);
            reserve(cast(int) items.length);
            foreach (item; items)
                pushNumber(item);
        }
        else
        {
            foreach (ref item; items)
                marshal!(frozen, record)(item);
        }
    }

    // Values that come from a script.

    /// Convert the value at `index`. Whoever asks for a handle releases it.
    private T read(T)(int index)
    {
        static if (is(T == Executor))
            return readExecutor(index);
        else static if (!is(T == Plain!T))
            return cast(T) read!(Plain!T)(index);
        else
        {
            static assert(!obstacle!(T, Way.input)().length, obstacle!(T, Way.input)());
            enterConversion();
            scope (exit)
                conversion.level--;
            charge(0);
            return readPlain!T(index);
        }
    }

    private T readPlain(T)(int index)
    {
        pragma(inline, true);
        enum kind = kindOf!T;
        static if (kind == Kind.any)
            return readAny(index);
        else static if (kind == Kind.nil)
        {
            require(lua_type(state, index) <= Tag.nil, Failure.argument, "Expected nil");
            return null;
        }
        else static if (kind == Kind.optional)
            return lua_type(state, index) <= Tag.nil ? T.init : T(read!(OptionalOf!T)(index));
        else static if (kind == Kind.enumeration)
            return readEnum!T(index);
        else static if (kind == Kind.codec)
            return readCodec!T(index);
        else static if (kind == Kind.union_)
            return readUnion!T(index);
        else static if (kind == Kind.copied)
            return readCopied!T(index);
        else static if (kind == Kind.object)
            return readObject!T(index);
        else
        {
            // The records and the lists of a script get their own names in the message. See `refusal`.
            demand(lua_type(state, index) == shape!T, Failure.argument, "Expected " ~ shapeText!T);
            static if (kind == Kind.boolean)
                return lua_toboolean(state, index) != 0;
            else static if (kind == Kind.number)
                return number!T(lua_tonumberx(state, index, null));
            else static if (kind == Kind.text)
                return readText(index);
            else static if (kind == Kind.bytes)
                return ByteString(cast(immutable(ubyte)[]) copyString(index));
            else static if (kind == Kind.vector)
                return readVector(index);
            else static if (kind == Kind.handle)
                return T(retainAt(index));
            else static if (kind == Kind.record)
                return readRecord!T(index);
            else static if (kind == Kind.map)
                return readMap!T(index);
            else static if (kind == Kind.list)
                return readList!T(index);
            else
                static assert(false, "Unsupported Luau input: " ~ T.stringof);
        }
    }

    private Executor readExecutor(int index)
    {
        if (lua_type(state, index) == Tag.nil)
            return Executor();
        return Executor(Coroutine(retainAt(index, new Control(this))));
    }

    private Value readAny(int index)
    {
        switch (lua_type(state, index))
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
            return Value(read!Coroutine(index));
        case Tag.buffer:
            return Value(read!Buffer(index));
        default:
            throw new LuauException(Failure.argument, "Unsupported dynamic value");
        }
    }

    private string copyString(int index)
    {
        auto text = textAt(index);
        charge(text.length);
        return text.idup;
    }

    private string readText(int index)
    {
        auto text = copyString(index);
        checkText(text);
        return text;
    }

    private Vector readVector(int index)
    {
        auto parts = lua_tovector(state, index);
        return Vector(number!float(parts[0]), number!float(parts[1]), number!float(parts[2]));
    }

    private T readEnum(T)(int index)
    {
        requireRegistered!T();
        auto label = read!string(index);
        static foreach (i, member; EnumMembers!T)
        {
            if (label == __traits(allMembers, T)[i])
                return member;
        }
        throw new LuauException(Failure.argument, "Unknown enum member");
    }

    private T readCodec(T)(int index)
    {
        auto wire = read!(WireOf!T)(index);
        return CodecOf!T.decode(wire);
    }

    private T readUnion(T)(int index)
    {
        static foreach (Variant; T.Types)
        {
            if (admits!Variant(index))
                return T(read!Variant(index));
        }
        throw new LuauException(Failure.argument, "Expected " ~ typeText!T);
    }

    private T readCopied(T)(int index)
    {
        TypeBinding* type = typeid(T) in types;
        T value;
        demand(type !is null && mx_copyvalue(state, index,
                type.meta.control.slot, &value, T.sizeof) != 0,
                Failure.argument, "Expected " ~ typeText!T);
        return value;
    }

    private T readObject(T)(int index)
    {
        immutable id = mx_object(state, index);
        demand(id != 0, Failure.argument, "Expected " ~ typeText!T);
        auto entry = find(id);
        require(entry !is null, Failure.invalidReference, "Invalid native object");
        auto object = cast(T) entry.instance;
        demand(object !is null, Failure.argument, "Expected " ~ typeText!T);
        return object;
    }

    private struct TableAncestor
    {
        const(void)* identity;
        TableAncestor* previous;
    }

    /// The entries of the table at a stack index. `next` leaves a key and its value on top. A table that
    /// is inside itself is refused, and the end restores the stack. The value cannot move meanwhile.
    private struct TableWalk
    {
        private VM vm;
        private int table, base, position;
        private TableAncestor ancestor;
        /// Entries that were visited.
        size_t seen;

        @disable this(this);

        void open(VM owner, int index)
        {
            base = lua_gettop(owner.state);
            table = index > 0 ? index : base + index + 1;
            // The identity of a rooted table survives the growth of the stack.
            ancestor = TableAncestor(lua_topointer(owner.state, table), owner.conversion.ancestor);
            for (auto outer = ancestor.previous; outer; outer = outer.previous)
                require(outer.identity != ancestor.identity, Failure.argument,
                        "Cyclic by-copy table");
            owner.conversion.ancestor = &ancestor;
            vm = owner;
        }

        ~this()
        {
            if (!vm)
                return;
            vm.conversion.ancestor = ancestor.previous;
            lua_settop(vm.state, base);
        }

        bool next()
        {
            pragma(inline, true);
            if (position)
            {
                ++seen;
                lua_settop(vm.state, base);
            }
            position = vm.nextEntry(table, position);
            return position >= 0;
        }

        size_t length()
        {
            return lua_objlen(vm.state, table);
        }
    }

    private T readRecord(T)(int index)
    {
        TableWalk entries;
        entries.open(this, index);
        T result;
        static foreach (i, Field; Fields!T)
        {
            // The first variant would be the default otherwise.
            static if (kindOf!Field == Kind.union_ && nullable!Field)
                result.tupleof[i] = absent!Field;
        }
        scope (failure)
            releaseConverted(result);
        charge(T.sizeof);

        bool[Fields!T.length + Literals!T.length] present;
        while (entries.next)
        {
            // The text of the VM serves for the comparison. Only an error copies it.
            const key = textAt(-2);
            charge(key.length);
            immutable position = readField(result, key);
            if (position < 0)
                throw new LuauException(Failure.argument,
                        "Unknown record field " ~ memberName(-2) ~ suggestion(memberName(-2),
                            [FieldNameTuple!T, Literals!T]));
            present[position] = true;
        }

        static foreach (i, name; AliasSeq!(FieldNameTuple!T, Literals!T))
        {
            static if (i >= Fields!T.length || !nullable!(Fields!T[i]))
                demand(present[i], Failure.argument, "Missing record field " ~ name);
        }
        return result;
    }

    /// Read the entry on top of the stack into the field of this name, or compare it with the constant.
    /// Return the position of either, or -1 if there is none.
    private int readField(T)(ref T record, const(char)[] key)
    {
        pragma(inline, true);
        static foreach (i, name; FieldNameTuple!T)
        {
            if (key == name)
            {
                record.tupleof[i] = readPart!(Fields!T[i])(-1, "field " ~ name);
                return i;
            }
        }
        static foreach (i, name; Literals!T)
        {
            if (key == name)
            {
                demand(holds(-1, __traits(getMember, T, name)),
                        Failure.argument, "Unexpected value of " ~ name);
                return Fields!T.length + i;
            }
        }
        return -1;
    }

    private T readMap(T)(int index)
    {
        alias K = KeyType!T, E = ValueType!T;
        TableWalk entries;
        entries.open(this, index);
        T result;
        scope (failure)
            releaseConverted(result);

        while (entries.next)
        {
            K key = read!K(-2);
            require(key !in result, Failure.argument, "Duplicate converted key");
            charge(K.sizeof + E.sizeof);
            result[key] = readPart!E(-1, "key ", key);
        }
        return result;
    }

    private T readList(T)(int index)
    {
        alias E = ItemOf!T;
        TableWalk entries;
        entries.open(this, index);
        immutable length = entries.length;
        require(length <= conversion.elements
                && length <= conversion.bytes / E.sizeof, Failure.limit, "Array limit");
        static if (isStaticArray!T)
        {
            require(length == T.length, Failure.argument, "Array length mismatch");
            T result;
        }
        else
            auto result = new E[length];
        conversion.bytes -= length * E.sizeof;
        scope (failure)
            releaseConverted(result);

        while (entries.next)
        {
            immutable at = read!size_t(-2);
            require(at > 0 && at <= length, Failure.argument, "Expected dense array keys");
            result[at - 1] = readPart!E(-1, "item ", at);
        }
        require(entries.seen == length, Failure.argument, "Sparse array");
        return result;
    }

    // Which type a value has, and why it does not fit.

    /// Whether the value belongs to `T`, as far as that decides between the alternatives that the
    /// compiler accepted. Reading it can still fail.
    private bool admits(T)(int index)
    {
        enum kind = kindOf!T;
        static if (kind == Kind.any)
            return true;
        else static if (kind == Kind.nil)
            return lua_type(state, index) <= Tag.nil;
        else static if (kind == Kind.optional)
            return lua_type(state, index) <= Tag.nil || admits!(OptionalOf!T)(index);
        else static if (kind == Kind.codec)
            return admits!(WireOf!T)(index);
        else static if (kind == Kind.enumeration)
            return holdsLabel!T(index);
        else static if (kind == Kind.union_)
            return holdsVariant!T(index);
        else static if (kind == Kind.object)
        {
            auto entry = find(mx_object(state, index));
            return entry && cast(T) entry.instance;
        }
        else static if (kind == Kind.copied)
        {
            TypeBinding* type = typeid(T) in types;
            return type && mx_copyvalue(state, index, type.meta.control.slot, null, T.sizeof);
        }
        else static if (kind == Kind.record)
            return lua_type(state, index) == Tag.table && holdsLiterals!T(index);
        else
            return lua_type(state, index) == shape!T;
    }

    private bool holdsLabel(T)(int index)
    {
        static foreach (label; __traits(allMembers, T))
        {
            if (holds(index, label))
                return true;
        }
        return false;
    }

    private bool holdsVariant(T)(int index)
    {
        static foreach (Variant; T.Types)
        {
            if (admits!Variant(index))
                return true;
        }
        return false;
    }

    private bool holdsLiterals(T)(int table)
    {
        static foreach (name; Literals!T)
        {
            if (!holdsField(table, name, __traits(getMember, T, name)))
                return false;
        }
        return true;
    }

    private bool holdsField(int table, string name, string text)
    {
        pushAgain(table);
        auto op = Operation(code: OpCode.field, name: name.ptr);
        run(op, 1);
        scope (exit)
            pop();
        return holds(-1, text);
    }

    /// Whether the value is this text.
    private bool holds(int index, string text)
    {
        auto found = textAt(index);
        return found !is null && found == text;
    }

    /// Where a conversion failed, from the outermost part inwards, and what fits there. Only a failure
    /// writes it, and `refusal` reads it.
    private struct Trouble
    {
        LuauException cause;
        string place, expected;
    }

    /// Read a part of a larger value and remember which one it was if it does not fit.
    private T readPart(T, Place...)(int index, Place place)
    {
        import std.conv : text;

        try
            return read!T(index);
        catch (LuauException cause)
        {
            if (trouble.cause !is cause)
                trouble = Trouble(cause, "", typeText!T);
            trouble.place = ", " ~ text(place) ~ trouble.place;
            throw cause;
        }
    }

    /// Read a value that a script passed as `subject`.
    private T readFor(T)(int index, string subject)
    {
        try
            return read!T(index);
        catch (LuauException cause)
            throw refusal!T(cause, subject);
    }

    /// The error for a value that a script passed as `subject`: which part does not fit, and what would.
    private LuauException refusal(T)(LuauException cause, string subject)
    {
        import std.algorithm : startsWith;

        const kind = cause.diagnostic.kind;
        // A codec can have an answer of its own.
        if (cause.diagnostic.code != codeOf(kind) || (kind != Failure.argument
                && kind != Failure.invalidReference && kind != Failure.limit))
            return cause;

        Trouble found = trouble.cause is cause ? trouble : Trouble(cause, "", typeText!T);
        trouble = Trouble.init;
        string reason = cause.msg;
        // `T` has a better name than the kind of the value.
        if (reason == "Expected table")
            reason = "Expected " ~ found.expected;
        else if (kind == Failure.argument && !reason.startsWith("Expected"))
            reason ~= ". Expected " ~ found.expected;
        if (reason.length > 1 && reason[1] >= 'a' && reason[1] <= 'z')
            reason = cast(char)(reason[0] | 0x20) ~ reason[1 .. $];
        return new LuauException(kind, subject ~ found.place ~ ": " ~ reason);
    }
}

/// The fields of a record as `OpCode.record` takes them.
private template RecordLayout(T)
{
    /// What the names and the constants add to the budget. Each one counts like a value that crosses.
    enum size_t names = fields.length + Literals!T.length;
    /// ditto
    enum size_t bytes = () {
        size_t total;
        static foreach (name; AliasSeq!(Literals!T, FieldNameTuple!T))
            total += name.length;
        static foreach (name; Literals!T)
            total += __traits(getMember, T, name).length;
        return total;
    }();

    static immutable RecordField[Literals!T.length + Fields!T.length] fields = () {
        RecordField[] fields;
        static foreach (name; Literals!T)
        {
            {
                enum string constant = __traits(getMember, T, name);
                fields ~= RecordField(name.ptr, (constant ~ '\0').ptr, constant.length);
            }
        }
        static foreach (name; FieldNameTuple!T)
            fields ~= RecordField(name.ptr);
        return fields;
    }();
}

/// What a script has to pass for a `T`, in an error message.
private string typeText(T)()
{
    import std.array : join;

    enum kind = kindOf!T;
    static if (kind == Kind.any)
        return "any value";
    else static if (kind == Kind.union_)
    {
        string[] variants;
        static foreach (Variant; T.Types)
            variants ~= typeText!Variant;
        return variants.join(" | ");
    }
    else static if (kind == Kind.optional)
        return typeText!(OptionalOf!T) ~ " | nil";
    else static if (kind == Kind.enumeration)
        return `"` ~ [__traits(allMembers, T)].join(`" | "`) ~ `"`;
    else static if (kind == Kind.codec)
        return typeText!(WireOf!T);
    else static if (kind == Kind.record)
        return recordName!T;
    else static if (kind == Kind.copied || kind == Kind.object)
        return publicName!T;
    else static if (kind == Kind.map)
        return "{[" ~ typeText!(KeyType!T) ~ "]: " ~ typeText!(ValueType!T) ~ "}";
    else static if (kind == Kind.list)
        return "{" ~ typeText!(ItemOf!T) ~ "}";
    else
        return shapeText!T;
}

/// The name that Luau gives to the values that become a `T`.
private string shapeText(T)()
{
    static immutable string[Tag.max + 1] names = [
        Tag.nil: "nil", Tag.boolean: "boolean", Tag.number: "number",
        Tag.vector: "vector", Tag.string: "string", Tag.table: "table",
        Tag.function_: "function", Tag.userdata: "userdata", Tag.thread: "thread",
        Tag.buffer: "buffer"
    ];
    return names[shape!T];
}

/// The arguments that the forms of a function accept.
private string forms(const Declaration contract)
{
    import std.algorithm : map;
    import std.array : join;
    import std.range : iota;

    return iota(contract.formCount).map!(i => "(" ~ contract.form(i)
            .parameters.map!(p => p.render()).join(", ") ~ ")").join(" | ");
}

/// Whether a value of `T` can hold handles. `Outer` are the records around it, one of which it can name.
private template ownsReferences(T, Outer...)
{
    enum kind = kindOf!T;
    enum owns(E) = .ownsReferences!(E, Outer, Unqual!T);
    static if (staticIndexOf!(Unqual!T, Outer) >= 0)
        enum ownsReferences = false;
    else static if (kind == Kind.handle)
        enum ownsReferences = true;
    else static if (kind == Kind.record)
        enum ownsReferences = anySatisfy!(owns, Fields!T);
    else static if (kind == Kind.any || kind == Kind.union_ || kind == Kind.pack)
        enum ownsReferences = anySatisfy!(owns, T.Types);
    else static if (kind == Kind.optional)
        enum ownsReferences = owns!(OptionalOf!T);
    else static if (kind == Kind.map)
        enum ownsReferences = owns!(ValueType!T);
    else static if (kind == Kind.list)
        enum ownsReferences = owns!(ItemOf!T);
    else
        enum ownsReferences = false;
}

/// Visit every handle inside a value. Later edits of the value do not change what was visited.
private void visitControls(T)(ref T value, scope void delegate(Control) visit)
{
    enum kind = kindOf!T;
    static if (!ownsReferences!T)
        return;
    else static if (kind == Kind.handle)
        visit(value.control);
    else static if (kind == Kind.any || kind == Kind.union_)
        value.match!((ref variant) => visitControls(variant, visit));
    else static if (kind == Kind.optional)
    {
        if (!value.isNull)
            visitControls(value.get, visit);
    }
    else
    {
        static if (kind == Kind.map || kind == Kind.list)
            alias parts = value;
        else
            alias parts = value.tupleof;
        foreach (ref part; parts)
            visitControls(part, visit);
    }
}

/// Release every handle inside a value that a conversion made.
private void releaseConverted(T)(ref T value)
{
    visitControls(value, (Control control) => drop(control));
}

/// Native owner for host factories. Closing it invalidates every live wrapper it owns.
final class ObjectScope
{
    private VM owner;
    private bool closed;
    private bool[long] ids;
    /// Runs each time the last object leaves.
    package(meykolau) void delegate() emptied;
    private this(VM vm)
    {
        owner = vm;
    }

    package(meykolau) @property bool empty() const
    {
        return !ids.length;
    }

    private void dropped(long id)
    {
        if (ids.remove(id) && empty && emptied && !closed)
            emptied();
    }

    /// Take ownership of an object of a registered `hostOwned` class.
    T adopt(T)(T object) if (is(T == class))
    {
        owner.check();
        require(!closed && object !is null, Failure.invalidReference, "Invalid object scope");
        TypeBinding* type = typeid(object) in owner.types;
        demand(type && !type.scriptOwned, Failure.configuration,
                "Not a registered host-owned class: " ~ typeid(object).name);
        auto existing = cast(void*) object in owner.identities;
        auto id = existing ? *existing : owner.attach(object, *type);
        Registration* entry = id in owner.objects;
        demand(!entry.owner || entry.owner is this, Failure.configuration,
                type.name ~ " already has another owner");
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

/// The coroutine of a task that started, or nothing if the task ended. The scheduler has admitted the
/// task, so `Limits.references` counts this handle and does not refuse it.
package(meykolau) struct Executor
{
    Coroutine thread;
}

/// A task that waits, as the scheduler continues it. The report tells whether the task ended.
package(meykolau) struct Continuation
{
    private Function proceed;
    private Coroutine executor;
    private Nullable!Table job;

    /// Continue without a result.
    bool advance()
    {
        return proceed.call!bool(executor, job);
    }

    /// Continue with the results of what the task waited for. The script receives an error in their
    /// place if one cannot cross the boundary.
    bool resume(Args...)(Args results)
    {
        auto owner = proceed.vm;
        immutable before = owner.entries;

        try
        {
            static if (Args.length == 1 && isTuple!(Args[0]))
                return proceed.call!bool(executor, job, true, results[0].expand);
            else
                return proceed.call!bool(executor, job, true, results);
        }
        catch (Exception failure)
        {
            if (owner.entries != before)
                throw failure;
            auto error = owner.explain(failure);
            return reject(error.diagnostic.kind, error.msg, error.diagnostic.code);
        }
    }

    /// Raise an error in the task.
    bool reject(Failure kind, string message, string code = null)
    {
        return proceed.call!bool(executor, job, false, message, code.length
                ? code : codeOf(kind), cast(int) kind);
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
        if (Registration* entry = id in owner.objects)
            owner.endLease(id, entry);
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

    /// Runs each time the last handle leaves.
    package(meykolau) void delegate() emptied;
    private this(VM vm)
    {
        owner = vm;
    }

    package(meykolau) @property bool empty() const
    {
        return !first && !others.length;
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
        Ref!k refValue = value.retain();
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
        foreach (Control control, unused; others)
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

    auto home = control.scopeOwner;
    control.scopeOwner = null;
    control.slot = 0;
    control.owner = null;
    if (!home)
        return;
    if (home.first is control)
        home.first = null;
    else
        home.others.remove(control);
    if (home.empty && home.emptied && !home.closed)
        home.emptied();
}

/// Handle of a table. Access is raw and never runs a metamethod.
alias Table = Ref!(Tag.table);
/// Handle of a function.
alias Function = Ref!(Tag.function_);
/// Handle of a coroutine.
alias Coroutine = Ref!(Tag.thread);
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

    static if (kind == Tag.function_)
    {
        /// View the function as a D delegate. It works as long as this handle.
        package(meykolau) D asDelegate(D)() if (isDelegate!D)
        {
            Function aliasRef = this;
            ReturnType!D invoke(Parameters!D args)
            {
                return aliasRef.call!(ReturnType!D)(args);
            }

            return &invoke;
        }

        /// Call the function and convert its results. A script error arrives as `LuauException`.
        T call(T = void, Args...)(Args args)
        {
            return callFor!(T, false)("The function", args);
        }

        /// Call the function for `subject`, which an error about the result names.
        package(meykolau) T callAs(T, Args...)(string subject, Args args)
        {
            return callFor!(T, true)(subject, args);
        }

        private T callFor(T, bool named, Args...)(string subject, Args args)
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

            ++owner.entries;
            char[1024] trace = void;
            char[201] source = void;
            if (auto status = mx_call(owner.state, args.length,
                    owner.allowance.total!"nsecs", trace.ptr, trace.length,
                    source.ptr, source.length))
                throw callFailure(owner.state, status, source.ptr, trace.ptr, control.source);

            immutable count = lua_gettop(owner.state) - access.base;
            require(count <= owner.limits.results, Failure.limit, "Result limit");

            static if (isTuple!T)
            {
                require(count == T.Types.length, Failure.argument, "Return count mismatch");
                Tuple!(staticMap!(Plain, T.Types)) result;
                scope (failure)
                    releaseConverted(result);
                static foreach (i, E; result.Types)
                    result[i] = owner.read!E(access.base + cast(int) i + 1);
                return *cast(T*)&result;
            }
            else static if (!is(T == void))
            {
                demand(count == 1, Failure.argument, subject ~ " must return exactly one value");
                static if (named)
                    return owner.readFor!T(-1, subject);
                else
                    return owner.read!T(-1);
            }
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
            enum reason = obstacle!(T, Way.declared)();
            static assert(!reason.length, reason);
            auto owner = vm;
            TypeBinding* type = typeid(T) in owner.types;
            if (!type)
                return false;
            owner.push(this);
            scope (exit)
                owner.pop();
            return mx_copyvalue(owner.state, -1, type.meta.control.slot, &value, T.sizeof) != 0;
        }
    }

    static if (kind == Tag.table)
    {
        /// The address of the table, for a comparison while something else keeps it alive.
        package(meykolau) const(void)* identity()
        {
            auto owner = vm;
            owner.push(this);
            scope (exit)
                owner.pop();
            return lua_topointer(owner.state, -1);
        }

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
            {
                foreach (ref TableEntry item; entries)
                    item.release();
            }

            for (int at = owner.nextEntry(table, 0); at >= 0; at = owner.nextEntry(table, at))
            {
                require(entries.length < maxEntries, Failure.limit, "Raw table entry limit");
                immutable text = owner.textAt(-2).length + owner.textAt(-1).length;
                require(text <= maxStringBytes, Failure.limit, "Raw table string budget");
                maxStringBytes -= text;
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
    private CallContext context;
    private int index;

    /// Convert the argument. Handles in the result expire with the call.
    T read(T)()
    {
        auto frame = context.live;
        auto value = frame.convert!T(index);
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
        return context.live.convert!T(index);
    }
}

/// Arguments and results of one call to a manual binding.
struct CallContext
{
    private Frame frame;
    private ulong serial;

    /// The VM can use the frame of an earlier call again, and then the number differs.
    private Frame live()
    {
        require(frame !is null && frame.serial == serial,
                Failure.invalidReference, "Expired callback frame");
        frame.owner.threadCheck();
        require(frame.owner.frame is frame, Failure.invalidReference, "Expired callback frame");
        return frame;
    }

    /// Number of arguments, including a receiver.
    @property int length()
    {
        return live.count;
    }

    /// One argument, counted from zero.
    Borrowed argument(int index)
    {
        require(index >= 0 && index < live.count, Failure.argument, "Argument index out of range");
        return Borrowed(this, index + 1);
    }

    /// Add one result. Use `transfer` for a fresh handle.
    void append(T)(T result)
    {
        auto at = live;
        at.results += at.owner.publish(result);
        require(at.results <= at.owner.limits.results, Failure.limit, "Result limit");
    }

    /// Answer through a `Completion` instead of `append`. The declaration must have `suspends`.
    void suspend(T)(scope void delegate(Completion!T) begin)
    {
        auto at = live;
        require(begin !is null, Failure.argument, "Empty operation");
        require(!at.waits && !at.results, Failure.runtime, "The call has a result already");
        at.waits = true;
        at.owner.suspend!T(begin);
    }
}

/// The state behind a `CallContext`. A VM keeps its frames and uses them again.
private final class Frame
{
    VM owner;
    /// Identity of the call in progress, or zero.
    ulong serial;
    ReferenceScope roots;
    /// What names the arguments after the first `offset` ones.
    const(Declaration)* contract;
    /// The property that the call writes. Its value comes after the object and the name.
    string written;
    int count, results, offset;
    bool waits;

    this(VM owner)
    {
        this.owner = owner;
    }

    T convert(T)(int index)
    {
        try
            return owner.read!T(index);
        catch (LuauException cause)
        {
            if (written.length && index == 3)
                throw owner.refusal!T(cause, "Property " ~ written);
            immutable at = index - 1 - offset;
            if (!contract || at < 0 || at >= contract.parameters.length)
                throw cause;
            throw owner.refusal!T(cause, "Argument " ~ contract.parameters[at].name);
        }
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
        case Tag.vector:
            auto parts = lua_tovector(owner.state, index);
            return numberText(parts[0]) ~ ", " ~ numberText(parts[1]) ~ ", " ~ numberText(parts[2]);
        case Tag.table:
            return owner.jsonNull && lua_topointer(owner.state,
                    index) is owner.jsonNull ? "null" : "table";
        case Tag.function_:
            return "function";
        case Tag.thread:
            return "thread";
        case Tag.buffer:
            return "buffer";
        case Tag.userdata:
            if (auto message = mx_errortext(owner.state,
                    index))
                return clip(diagnosticText(fromStringz(message)), limit);
            try
                return clip(diagnosticText(owner.textOf(index)), limit);
            catch (Exception)
                return owner.typeName(index);
        default:
            return "unknown";
        }
    }
}

/// `tostring` of a userdata.
private final class TextAccess : Callback
{
    this(VM vm)
    {
        owner = vm;
    }

    override int invoke()
    {
        return owner.publish(owner.textOf(1));
    }
}

private final class ManualCallback : Callback
{
    private Declaration contract;
    private void delegate(CallContext) handler;
    /// The type of the receiver if this is a method.
    private TypeBinding type;
    /// For each form, what it returns. Known once every shape is.
    private VM.NominalResult[][] results;

    this(VM vm, Declaration contract, void delegate(CallContext) handler, TypeBinding type = null)
    {
        owner = vm;
        this.contract = contract;
        this.handler = handler;
        this.type = type;
    }

    override bool suspends()
    {
        return contract.suspends || contract.overloads.canFind!(alt => alt.suspends);
    }

    override int invoke()
    {
        if (!contract.query)
            owner.effect();
        require(owner.permits(contract.capability), Failure.permission, "Missing capability");
        if (type && !owner.instance(1, type))
            throw owner.misplaced(type, contract.name);

        auto context = owner.enterFrame();
        auto frame = context.frame;
        scope (exit)
            owner.leaveFrame();
        frame.offset = type ? 1 : 0;
        immutable chosen = contract.select(frame.count - frame.offset,
                index => owner.textAt(cast(int) index + 1 + frame.offset));
        demand(chosen >= 0, Failure.argument,
                "The arguments do not fit. Expected " ~ contract.forms);
        frame.contract = &contract.form(chosen);

        handler(context);

        require(frame.waits == frame.contract.suspends, Failure.argument,
                "The declaration and the binding disagree on suspension");
        if (frame.waits)
            return suspended;
        require(frame.results == frame.contract.resultCount, Failure.argument,
                "Manual result count mismatch");
        checkNominalResults(chosen);
        return frame.results;
    }

    private void checkNominalResults(size_t form)
    {
        if (!owner.shapes.length)
            return;
        if (!results)
        {
            foreach (i; 0 .. contract.formCount)
                results ~= owner.nominalResults(contract.form(i).type);
        }
        owner.checkResults(results[form]);
    }
}

private abstract class Callback
{
    VM owner;
    /// See `VM.bindWatched`.
    void delegate() nothrow collected;
    size_t bodyBytes()
    {
        return typeid(this).initializer.length;
    }

    /// Whether `invoke` can return `suspended`.
    bool suspends()
    {
        return false;
    }

    abstract int invoke();
}

/// Reads or writes the property whose number the bridge found, or explains why a name leads nowhere.
private final class MemberAccess : Callback
{
    this(VM vm)
    {
        owner = vm;
    }

    override int invoke()
    {
        immutable number = owner.member;
        if (number > 0)
            return owner.properties[number - 1].get(owner);
        if (number == 0)
            throw missing();
        owner.effect();
        owner.properties[-number - 1].set(owner);
        return 0;
    }

    private LuauException missing()
    {
        immutable name = owner.memberName(2);
        auto entry = owner.find(mx_object(owner.state, 1));
        if (!entry && !mx_copytype(owner.state, 1))
            return new LuauException(Failure.invalidReference, "Invalid native object");
        if (lua_gettop(owner.state) > 2 && entry && entry.type.members.contains(name))
            return owner.readOnly(1, name);
        return new LuauException(Failure.argument, owner.typeName(1) ~ " has no member " ~ name ~ (entry
                ? owner.suggestMember(entry.type, name) : ""));
    }
}

/// A field or a property of a class or of a copied value.
private final class MemberProperty(T, string name) : Property
{
    private alias Origin = MemberOwner!(T, name);
    private alias member = Member!(Origin, name);
    private enum label = publicName!member;
    static if (isWritable!(T, name))
        private alias V = Written!(Origin, name);

    override int get(VM vm)
    {
        static if (isProperty!member && !hasUDA!(member, Query))
            vm.effect();
        auto object = vm.read!T(1);
        return vm.publish(__traits(getMember, object, name));
    }

    static if (isWritable!(T, name) && isProperty!member)
    {
        override void set(VM vm)
        {
            auto object = vm.read!T(1);
            auto value = vm.readFor!V(3, "Property " ~ label);
            scope (exit)
                releaseConverted(value);
            __traits(getMember, object, name) = value;
        }
    }
    else static if (isWritable!(T, name))
    {
        override void set(VM vm)
        {
            auto object = vm.read!T(1);
            auto value = vm.readFor!V(3, "Property " ~ label);
            static if (ownsReferences!V)
                keep(vm, object, value);
            __traits(getMember, object, name) = value;
        }

        /// The field holds the handles until the next value or the end of the object.
        private void keep(VM vm, T object, ref V value)
        {
            auto roots = new ReferenceScope(vm);
            visitControls(value, &roots.adopt);
            Registration* entry = vm.identities[cast(void*) object] in vm.objects;
            if (ReferenceScope* previous = label in entry.fields)
                previous.close();
            entry.fields[label] = roots;
        }
    }
}

/// A property of a shape that an object of the host implements.
private final class ObjectProperty(T, Members, string name) : Property
{
    private alias group = ShapeMember!(Members, name);
    private enum getter = Inputs!(group[0]).length == 1 ? 0 : 1;
    private Members object;

    this(Members object)
    {
        this.object = object;
    }

    override int get(VM vm)
    {
        static if (!hasUDA!(group[getter], Query))
            vm.effect();
        return vm.publish(__traits(getMember, object, name)(vm.read!T(1)));
    }

    static if (group.length == 2)
    {
        override void set(VM vm)
        {
            alias V = Inputs!(group[1 - getter])[1];
            auto subject = vm.read!T(1);
            auto value = vm.readFor!V(3, "Property " ~ publicName!(group[0]));
            scope (exit)
                releaseConverted(value);
            __traits(getMember, object, name)(subject, value);
        }
    }
}

/// A property whose name exists only at run time.
private final class ManualProperty : Property
{
    private Declaration declaration;
    private void delegate(CallContext) reader, writer;
    private VM.NominalResult[] expected;

    this(Declaration declaration, void delegate(CallContext) reader,
            void delegate(CallContext) writer)
    {
        this.declaration = declaration;
        this.reader = reader;
        this.writer = writer;
    }

    private int access(VM vm, void delegate(CallContext) handler, int results, string written = null)
    {
        if (!declaration.query)
            vm.effect();
        auto context = vm.enterFrame();
        scope (exit)
            vm.leaveFrame();
        context.frame.written = written;
        handler(context);
        require(context.frame.results == results, Failure.argument, "Invalid property result");
        return results;
    }

    override int get(VM vm)
    {
        access(vm, reader, 1);
        if (!expected)
            expected = vm.nominalResults(declaration.type);
        vm.checkResults(expected);
        return 1;
    }

    override void set(VM vm)
    {
        if (!writer)
            super.set(vm);
        access(vm, writer, 0, declaration.name);
    }
}

// What a binding calls. Each target knows the signature of a D function and how to call it. One with a
// `Subject` receives the object that the script passes before the arguments.

/// What every target knows about its function, as `Signed`. `leading` tells how many inputs of the
/// signature are no arguments.
private template Signature(alias fn, Object = void, size_t leading = 0)
{
    alias Function = fn;
    alias Subject = Object;
    alias Arguments = Inputs!fn[leading .. $];
    alias Presets = InputDefaults!fn[leading .. $];
}

/// A function that needs nothing else.
private struct FunctionTarget(alias fn)
{
    alias Signed = Signature!fn;
    enum query = hasUDA!(fn, Query);

    auto call(Args...)(auto ref Args args)
    {
        return fn(args);
    }
}

/// A delegate or a function pointer.
private struct HandlerTarget(D)
{
    alias Signed = Signature!D;
    D handler;
    bool query;
    /// A Luau library calls it with arguments that the script does not know.
    bool internal;

    auto call(Args...)(auto ref Args args)
    {
        return handler(args);
    }
}

private struct ConstructorTarget(T, alias fn)
{
    alias Signed = Signature!fn;
    enum query = hasUDA!(fn, Query);

    T call(Args...)(auto ref Args args)
    {
        static if (is(T == class))
            return new T(args);
        else
            return T(args);
    }
}

/// A method of the object that the script passes.
private struct MethodTarget(T, string name, alias fn)
{
    alias Signed = Signature!(fn, T);
    enum query = hasUDA!(fn, Query);

    auto call(Args...)(T subject, auto ref Args args)
    {
        return __traits(getMember, subject, name)(args);
    }
}

/// A method of an object of the host, as a function of a module.
private struct ObjectTarget(T, string name, alias fn)
{
    alias Signed = Signature!fn;
    enum query = hasUDA!(fn, Query);
    T object;

    auto call(Args...)(auto ref Args args)
    {
        return __traits(getMember, object, name)(args);
    }
}

/// A method of an object of the host that implements a member of a shape. Its first parameter, after the
/// `Completion`, is the object that the script passes.
private struct ShapeTarget(T, string name, alias fn)
{
    alias Signed = Signature!(fn, Unqual!(Inputs!fn[0]), 1);
    enum query = hasUDA!(fn, Query);
    T object;

    auto call(Args...)(Signed.Subject subject, auto ref Args args)
    {
        static if (.suspends!fn)
            return __traits(getMember, object, name)(args[0], subject, args[1 .. $]);
        else
            return __traits(getMember, object, name)(subject, args);
    }
}

/// Stack slots before the arguments.
private enum subjects(Target) = is(Target.Signed.Subject == void) ? 0 : 1;

/// One D function that scripts call.
private final class TypedCallback(Target) : Callback
{
    private alias fn = Target.Signed.Function;
    private alias Values = Tuple!(Target.Signed.Arguments);
    /// An internal function records by itself what its caller waits for.
    private enum internal = is(ReturnType!fn == Suspended);
    private Target target;
    /// The type that a script finds a method in.
    private TypeBinding type;

    this(VM vm, Target target, TypeBinding type = null)
    {
        owner = vm;
        this.target = target;
        this.type = type;
    }

    override bool suspends()
    {
        return .suspends!fn || internal;
    }

    override int invoke()
    {
        if (!target.query)
            owner.effect();
        require(owner.permits(requiredCapability!fn), Failure.permission, "Missing capability");
        static if (subjects!Target)
        {
            auto object = owner.receiver!(Target.Signed.Subject)(type, publicName!fn);
            alias subject = AliasSeq!object;
        }
        else
            alias subject = AliasSeq!();

        // Handles in the arguments end with the call.
        static if (ownsReferences!Values || anySatisfy!(isDelegate, Values.Types))
        {
            scope roots = new ReferenceScope(owner);
            scope (exit)
                roots.close();
        }
        else
            ReferenceScope roots;
        Values values;
        readArguments(values, roots);

        static if (.suspends!fn)
            return owner.suspend!(Parameters!fn[0].Result)(done => target.call(subject,
                    done, values.expand));
        else static if (internal || is(ReturnType!fn == void)
                && !is(Target == ConstructorTarget!A, A...))
        {
            target.call(subject, values.expand);
            return internal ? suspended : 0;
        }
        else
            return owner.publish(target.call(subject, values.expand));
    }

    private void readArguments(ref Values values, ReferenceScope roots)
    {
        immutable count = lua_gettop(owner.state) - subjects!Target;
        if (count > Values.length)
            throw excess(count);

        static foreach (i, T; Values.Types)
        {
            {
                // The parameter can be `const`, and nobody has seen the value yet.
                auto slot = cast(Plain!T*)&values[i];
                try
                    *slot = argument!i(i < count, roots);
                catch (LuauException cause)
                    throw refuse!i(cause);
                static if (ownsReferences!T)
                    visitControls(*slot, &roots.adopt);
            }
        }
    }

    /// Read one argument. A script can leave out the last ones.
    private Plain!(Values.Types[i]) argument(size_t i)(bool given, ReferenceScope roots)
    {
        alias T = Plain!(Values.Types[i]);
        enum index = i + 1 + subjects!Target;
        static if (!is(Target.Signed.Presets[i] == void))
        {
            if (!given || lua_type(owner.state, index) == Tag.nil)
                return cast(T) Target.Signed.Presets[i];
        }
        else static if (nullable!T)
        {
            if (!given)
                return absent!T;
        }
        else
            require(given, Failure.argument, "Missing value");

        static if (isDelegate!T)
        {
            Function script = owner.read!Function(index);
            roots.adopt(script.control);
            return script.asDelegate!T();
        }
        else
            return owner.read!T(index);
    }

    // The errors are kept apart from `invoke`, which a call that succeeds runs.

    private LuauException refuse(size_t i)(LuauException cause)
    {
        import std.conv : to;

        pragma(inline, false);
        static if (is(typeof(target.internal)))
        {
            if (target.internal)
                return cause;
        }
        enum name = ParameterIdentifierTuple!fn[$ - Values.length + i];
        return owner.refusal!(Values.Types[i])(cause,
                "Argument " ~ (name.length ? name : (i + 1).to!string));
    }

    private static LuauException excess(int count)
    {
        import std.conv : to;

        pragma(inline, false);
        enum most = Values.length;
        return new LuauException(Failure.argument, "Expected " ~ (most
                ? "at most " ~ most.to!string : "no") ~ (most == 1
                ? " argument" : " arguments") ~ ", got " ~ count.to!string);
    }
}

/// What a parameter that can be nil receives when the script leaves it out.
private T absent(T)()
{
    static if (kindOf!T == Kind.union_)
        return T(null);
    else
        return T.init;
}

/// How far the arguments are from the signature of a target, or -1 if they do not fit. An object that is
/// an instance of a subclass is farther than one of the class itself.
private int distance(Target)(VM vm, int count)
{
    if (count < 0 || count > Target.Signed.Arguments.length)
        return -1;

    int total;
    static foreach (i, T; Target.Signed.Arguments)
    {
        {
            alias Base = DispatchType!T;
            // Any value fits, but the caller has to pass one.
            enum any = kindOf!Base == Kind.any;
            enum optional = nullable!T || !is(Target.Signed.Presets[i] == void);
            enum index = i + 1 + subjects!Target;
            immutable given = i < count && (any || lua_type(vm.state, index) != Tag.nil);

            if (!given && !optional)
                return -1;
            if (given && !vm.admits!Base(index))
                return -1;
            static if (kindOf!Base == Kind.object)
            {
                if (given)
                    total += generations(vm.find(mx_object(vm.state, index)).instance, typeid(Base));
            }
        }
    }
    return total;
}

private int generations(Object object, TypeInfo_Class ancestor)
{
    int steps;
    for (auto type = typeid(object); type !is ancestor; type = type.base)
        ++steps;
    return steps;
}

/// The overloads of one name.
private final class OverloadGroup(Targets...) : Callback
{
    private Callback[Targets.length] candidates;
    private TypeBinding type;

    this(VM vm, Targets targets, TypeBinding type)
    {
        owner = vm;
        this.type = type;
        static foreach (i, Target; Targets)
            candidates[i] = new TypedCallback!Target(vm, targets[i], type);
    }

    override size_t bodyBytes()
    {
        auto total = super.bodyBytes();
        foreach (Callback candidate; candidates)
            total += candidate.bodyBytes();
        return total;
    }

    override bool suspends()
    {
        return candidates[].canFind!(candidate => candidate.suspends);
    }

    override int invoke()
    {
        immutable count = lua_gettop(owner.state) - subjects!(Targets[0]);
        int best = int.max;
        Callback chosen;
        static foreach (i, Target; Targets)
        {
            {
                immutable score = distance!Target(owner, count);
                if (score >= 0 && score <= best)
                {
                    chosen = score < best ? candidates[i] : null;
                    best = score;
                }
            }
        }

        if (!chosen)
            throw unfit();
        return chosen.invoke();
    }

    private LuauException unfit()
    {
        alias Subject = Targets[0].Signed.Subject;
        static if (kindOf!Subject == Kind.object)
        {
            if (!owner.instance(1, type))
                return owner.misplaced(type, publicName!(Targets[0].Signed.Function));
        }

        Declaration contract;
        static foreach (Target; Targets)
        {
            {
                auto form = describe!(Target.Signed.Function)();
                form.parameters = form.parameters[$ - Target.Signed.Arguments.length .. $];
                contract.overloads ~= form;
            }
        }
        return new LuauException(Failure.argument,
                "The arguments fit no overload. Expected " ~ contract.forms);
    }
}

private extern (C) int dispatchCallback(void* token, State* state, int member,
        char* message, size_t size) nothrow
{
    auto callback = cast(Callback) token;
    try
    {
        try
            return enterCallback(callback, state, member);
        catch (Exception failure)
            return transport(callback.owner.explain(failure), state, message[0 .. size]);
    }
    catch (Throwable defect)
        endProcess(defect);
}

private int enterCallback(Callback callback, State* state, int member)
{
    VM vm = callback.owner;
    vm.check();
    auto outer = CallState(vm.state, vm.frame, vm.inCallback, vm.beginBoundary());
    scope (exit)
    {
        vm.state = outer.state;
        vm.frame = outer.frame;
        vm.inCallback = outer.inCallback;
        vm.conversion = outer.conversion;
    }
    vm.state = state;
    vm.frame = null;
    vm.inCallback = true;
    vm.member = member;

    require(lua_gettop(state) <= vm.limits.arguments, Failure.limit, "Callback argument limit");
    immutable results = vm.run(callback);
    require(results == suspended || results <= vm.limits.results, Failure.limit,
            "Callback result limit");
    return results;
}

/// An Error cannot unwind the frames of Luau, so the process ends here. The report is all that the host
/// learns about the defect.
private noreturn endProcess(Throwable defect) nothrow
{
    import core.stdc.stdio : fflush, fputs, fwrite, stderr;

    fputs("Meykolau: a host function failed with an Error, and the process ends.\n", stderr);
    try
        for (Throwable cause = defect; cause; cause = cause.next)
        {
            cause.toString((in char[] part) {
                fwrite(part.ptr, 1, part.length, stderr);
            });
            fputs("\n", stderr);
        }
    catch (Throwable)
        fputs("The report of the Error failed too.\n", stderr);

    fflush(stderr);
    abort();
}

/// What a callback changes in its VM while it runs.
private struct CallState
{
    State* state;
    Frame frame;
    bool inCallback;
    VM.Conversion conversion;
}

/// Hand an error to the bridge, which raises it once no D code is on the stack.
private int transport(LuauException failure, State* state, char[] message) nothrow
{
    auto cause = failure.diagnostic;
    mx_failure_site(state, cause.code.ptr, cause.code.length, cause.source.ptr,
            cause.source.length, cause.trace.ptr, cause.trace.length);
    auto text = clip(failure.msg, message.length - 1);
    message[0 .. text.length] = text[];
    message[text.length] = 0;
    return -1 - cast(int) cause.kind;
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
            Table independent = table.retain();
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
    ByteString raw = vm.execute!ByteString("return string.char(255,0,10)", "bytes");
    enforce(raw.bytes == [255, 0, 10]);
    enforce(vm.execute!string("return 'a' .. string.char(0) .. 'b'", "nul") == "a\0b");
    auto buffer = vm.newBuffer(4);
    scope (exit)
        buffer.release();
    buffer.write(1, [1, 2]);
    enforce(buffer.copyBytes() == [0, 1, 2, 0]);
    assertThrown!LuauException(buffer.read(size_t.max, 1));
    Function echo = vm.execute!Function("return function(x) return x end", "echo");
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
    auto thread = new Thread({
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
    auto declaration = Declaration.function_("keep", apiType!int,
            Parameter("input", ApiType.record([
                ApiField("value", apiType!int())
    ])));
    vm.registerFunction(declaration, (CallContext call) {
        enforce(call.length == 1);
        escaped = call.argument(0);
        Table t = escaped.retain!Table();
        scope (exit)
            t.release();
        saved = scopeOwner.keep(t);
        call.append(t.get!int("value"));
    });
    enforce(vm.api.definitions.canFind("declare keep: (input: {value: number}) -> number"),
            vm.api.definitions);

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
    auto worker = new Thread({ Thread.sleep(5.msecs); token.request(); });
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
    enforce(logs == ["table\t7", "ok"] && vm.stats.logDropped == 1);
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
    auto thread = a.execute!Coroutine("return coroutine.create(function() end)", "foreign");
    auto userData = a.execute!OpaqueUserdata("return sample()", "foreign");
    auto buffer = a.newBuffer(1);
    auto tab = a.newTable();
    Function identity = b.execute!Function("return function(x) return x end", "echo");

    static foreach (v; AliasSeq!(f, thread, userData, buffer, tab))
    {
        assertThrown!LuauException(identity.call(v));
        v.release();
    }

    enforce(identity.call!long(9_007_199_254_740_991L) == 9_007_199_254_740_991L);
    assertThrown!LuauException(identity.call(9_007_199_254_740_992UL));
    assertThrown!LuauException(identity.call(double.infinity));
    assertThrown!LuauException(identity.call!bool(1));
    Vector vec = identity.call!Vector(Vector(1, 2, 3));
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
        vm.registerFunction("tick", () { return ++calls; });
        auto chunk = compile("return tick()", "compiled.luau", CompileOptions(mode));
        auto fn = vm.load(chunk);
        enforce(!calls && chunk.options.releaseProfile == mode);
        GC.collect();
        vm.collect();
        enforce(fn.call!int() == 1);
        fn.release();
        assertThrown!LuauException(compile("local =", "syntax.luau"));
        assertThrown!LuauException(compile("return '\xFF'", "bytes.luau"));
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
    Function fn = vm.execute!Function("return function(obj) return obj.value end", "limit");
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
    Function call = vm.execute!Function("return function(f) return f(7) end", "callHost");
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
            Table result = fn.call!Table();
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

/// A host keeps its objects and hands them out again while Luau collects the wrappers of the last time.
private Function rounds(VM vm, Sample[] kept)
{
    vm.register!Sample();
    vm.registerFunction("kept", () => kept);
    return vm.execute!Function(q{
        return function(count)
            for round = 1, count do
                for _ = 1, round * 7 do
                    local _waste = table.create(32)
                end
                for _, item in kept() do
                    assert(item:size() == 7)
                end
            end
        end
    }, "rounds");
}

unittest
{
    import std.exception : enforce;

    VMOptions options;
    options.limits.deadline = 10_000.msecs;
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    auto kept = new Sample[400];
    foreach (ref item; kept)
        item = new Sample;

    auto run = rounds(vm, kept);
    run.call(80);
    run.release();
    vm.collect();
    enforce(vm.stats.objects == 0);
}

/// If the new wrapper fails, an object that lost its old one meanwhile ends with it.
unittest
{
    import std.exception : enforce;

    auto kept = new Sample[24];
    foreach (ref item; kept)
        item = new Sample;

    bool complete;
    foreach (ordinal; 1 .. 4096)
    {
        auto vm = new VM;
        scope (exit)
            vm.close();
        auto run = rounds(vm, kept);
        auto lease = vm.execute!Sample("return kept()[1]", "leased");
        auto retention = vm.lease(lease);
        auto target = mx_attempts(vm.state) + ordinal;
        mx_fail(vm.state, target);
        try
            run.call(4);
        catch (LuauException failure)
            enforce(failure.diagnostic.kind == Failure.limit, failure.msg);

        complete = mx_attempts(vm.state) < target;
        mx_fail(vm.state, 0);
        run.release();
        vm.collect();
        enforce(vm.stats.objects == 1, "Only the retained object stays");
        retention.release();
        enforce(vm.stats.objects == 0);
        if (complete)
            break;
    }
    enforce(complete, "The sweep did not reach a clean run");
}

@ScriptValue private struct Tint
{
    @Expose double depth;
}

/// `tostring` and `print` agree, and neither of them shows an address.
unittest
{
    import std.conv : to;
    import std.exception : enforce;

    string[] printed;
    VMOptions options;
    options.logSink = (line) { printed ~= line; };
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    vm.register!Sample();
    vm.register!Tint();
    vm.registerFunction!createSample("sample");
    vm.registerFunction("tint", (double depth) => Tint(depth));
    vm.registerText!Tint((tint) {
        if (tint.depth < 0)
            throw new Exception("secret");
        return "Tint(" ~ tint.depth.to!string ~ ")";
    });
    vm.execute(q{
        assert(tostring(tint(0.5)) == "Tint(0.5)" and `{sample()}` == "Sample")
        assert(typeof(tint(1)) == "Tint")
        local ok, reason = pcall(tostring, tint(-1))
        assert(not ok and not string.find(reason.message, "secret", 1, true))
        print(tint(0.25), sample(), tint(-1))
    }, "text");
    enforce(printed == ["Tint(0.25)\tSample\tTint"], printed.to!string);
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
        auto manual = Declaration.function_("adjust", apiType!int);
        manual.capability = "modify";
        vm.registerFunction(manual, (CallContext c) { c.append(2); });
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
            enforce(!vm.api.definitions.canFind("update"));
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
    Function echo = vm.execute!Function("return function(x) return x end", "echo");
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
    auto thread = new Thread({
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
    Function read = vm.execute!Function(q{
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
    enforce(vm.api.json == second.api.json && vm.api.definitions == second.api.definitions);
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
    Table table = vm.execute!Table(q{
        local t = {}
        t[t] = function() return t end
        t[false] = buffer.create(2)
        t.text = coroutine.create(function() end)
        return t
    }, "entries");
    auto baseline = vm.referenceCount;
    auto entries = table.snapshot();
    enforce(entries.length == 3 && vm.referenceCount == baseline + 4);
    foreach (ref TableEntry item; entries)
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
    vm.registerFunction("create", () { return owners.adopt(new OwnerTest); });
    vm.registerFunction("noOwner", delegate OwnerTest() { return new OwnerTest; });
    Function saved = vm.execute!Function(q{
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
    Function identity = vm.execute!Function("return function(x) return x end", "tables");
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
    vm.registerFunction("two", delegate Returns!(int, int)() {
        return Returns!(int, int)(1, 2);
    });

    assertThrown!LuauException(vm.registerFunction("extra", delegate void() {}));
    auto table = vm.newTable();
    Table extra = table.retain();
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
    Buffer old = holder.data[0];
    Buffer saved = old.retain();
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
    vm.registerFunction("nested", () { vm.execute("return", "inner"); });
    assertThrown!LuauException(vm.execute("return 1234", "over", CompileOptions(false, 10)));
    enforce(vm.execute!int("return 123", "within", CompileOptions(false, 10)) == 123);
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
        Table expired = slots[index];
        slots[index] = table.retain();
        assertThrown!LuauException(expired.contains("x"));
        enforce(vm.referenceCount <= slots.length + 1);
    }
    foreach (ref Table slot; slots)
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
    enforce(!vm.api.definitions.canFind("secret"));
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
    vm.registerFunction("bytes", () {
        last = vm.newBuffer(4);
        return transfer(last);
    });

    vm.registerFunction("sharedBytes", () => sharedValue);
    vm.registerFunction("pairsOfBytes", () {
        auto owned = sharedValue.retain();
        return transfer(Returns!(Buffer, Buffer[])(owned, [owned, owned]));
    });

    auto manual = Declaration.function_("makePair", ApiType(TypeKind.pack, "",
            [ApiType.record(null), apiType!(int delegate())()]));
    vm.registerFunction(manual, (CallContext frame) {
        auto table = vm.newTable();
        scope (failure)
            table.release();
        auto fn = vm.bind(delegate int() { return 42; });
        frame.append(transfer(Returns!(Table, Function)(table, fn)));
    });

    auto dynamicResult = Declaration.function_("dynamicResult", apiType!Value);
    vm.registerFunction(dynamicResult, (CallContext frame) {
        frame.append(transfer(Value(vm.newTable())));
    });

    vm.registerFunction("maybe", () {
        Nullable!(Buffer[string]) optional;
        optional = ["value": vm.newBuffer(3)];
        return transfer(optional);
    });

    manual.name = "invalidPair";
    vm.registerFunction(manual, (CallContext frame) {
        frame.append(transfer(Returns!(Buffer, Table)(vm.newBuffer(1), foreign)));
    });

    manual.name = "shortPair";
    vm.registerFunction(manual, (CallContext frame) { frame.append(1); });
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
    auto d = Declaration.function_("manualTable", ApiType(TypeKind.pack),
            Parameter("t", ApiType.record(null)));
    vm.registerFunction(d, (CallContext c) {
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
        enforce(ex.msg == "Duplicate type name Nominal");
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
    import std.conv : to;
    import std.exception : collectException, enforce;

    VMOptions options;
    options.limits.objects = 16;
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    vm.register!Reading();
    vm.registerText!Reading((reading) => "reading " ~ reading.key.to!string);
    vm.registerShape!Reading("Reading", "", null);
    auto level = Declaration.property("level", apiType!double, true);
    vm.registerShape!Reading("AnalogReading", "Reading", [
        ManualBinding(level, (c) { c.append(c.argument(0).read!Reading.number); }, (c) {
            c.argument(0).read!Reading.number = c.argument(2).read!double;
        })
    ]);
    auto invalid = Declaration.function_("invalid", ApiType.named("AnalogReading"));
    vm.registerNamespace("samples", [
        ManualBinding(invalid, (frame) { frame.append(1); })
    ]);
    auto current = new Reading;
    current.origin = vm;
    current.key = 1;
    vm.setGlobal("reading", current);
    vm.registerFunction("copyReading", () => current);
    vm.execute("reading.level = 7; assert(({[reading]=true})[copyReading()] and reading.level == 7 and not pcall(function() return reading.calibrate end))",
            "reading");
    vm.execute("assert(typeof(reading) == 'AnalogReading' and type(reading) == 'userdata')",
            "named");
    vm.execute("assert(tostring(reading) == 'reading 1' and `{reading}` == 'reading 1')",
            "described");
    vm.execute("local ok,e=pcall(samples.invalid); assert(not ok and string.find(tostring(e),'Invalid nominal result',1,true))",
            "result");
    vm.execute("local ok,e=pcall(function() reading.level='high' end); assert(not ok and e.message=='Property level: expected number', e.message)",
            "value");
    auto baseline = vm.stats;
    Function read = vm.execute!Function("return function(x) return x.level end", "read");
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

    auto foreigner = new Reading;
    foreigner.origin = new VM;
    scope (exit)
        foreigner.origin.close();
    LuauException refused;
    // The first key is free in this VM, and the second belongs to a live object.
    foreach (key; [0, 1])
    {
        foreigner.key = key;
        refused = collectException!LuauException(read.call!double(foreigner));
        enforce(refused && refused.msg == "Foreign nominal object");
        enforce(vm.stats.objects == baseline.objects);
    }

    // A property that is no query counts as an effect.
    vm.deciding = true;
    refused = collectException!LuauException(read.call!double(current));
    enforce(refused && refused.diagnostic.kind == Failure.permission && vm.decisionViolation);
    vm.deciding = vm.decisionViolation = false;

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
        Table aliasRef = root.retain();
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
                foreach (ref TableEntry entry; entries)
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
    vm.registerFunction("sample", delegate(SampleInput v) { return v; });
    Buffer saved;
    vm.registerFunction("hold", (HeldInput v) {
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
        Function current = read.call!Function();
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
            LuauException failure = collectException!LuauException(script.call());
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
    vm.registerFunction("broken", delegate int() {
        throw new Exception("password at /srv/private");
    });
    vm.registerFunction("rejected", delegate int() {
        throw new LuauException(Failure.argument, "Expected");
    });
    // The boundary carries 255 bytes and never half a character.
    vm.registerFunction("verbose", delegate int() {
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
    vm.registerFunction("ticket", delegate Ticket() { return new Ticket; });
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
    Thread[] threads;
    foreach (producer; 0 .. producers)
        threads ~= (long base) {
        return new Thread({
            foreach (i; 0 .. requests)
            {
                auto token = new Cancellation(queue, base + i);
                token.request();
                token.request();
            }
        });
    }(producer * requests);
    foreach (Thread thread; threads)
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
    foreach (Thread thread; threads)
        thread.join();
    enforce(received == producers * requests && queue.empty);
}

// No single library call, load or conversion escapes the deadline. Without a check inside it,
// each of these runs for seconds to hours.
unittest
{
    import std.algorithm : cartesianProduct, map;
    import std.array : array, join;
    import std.conv : to;
    import std.exception : enforce;
    import std.range : chunks;

    // Every text made of one part per row has the same hash in Luau, whose hash has no key.
    // The rows stand in the order in which the hash consumes them, from the end of the text.
    static immutable rows = [
        "wMcA5OcAVPcA3jcAwndAVodA5pdA3KfAw0fA3KCBw0CBwnEBVoEB5pEBwMFB5OFB",
        "8T0AYU0AzV0AYt1A8u1Azw1A184AR94A1W5AsY5ARZ5ARw6Asx6A1z6Az87AY97A",
        "viABUjAB8kABUIBBvJBB8LBBMiBBnjBB0lBB0ICBnKCBMLCBidGBHeGBHDHBiEHB",
        "0qDAQrDArsDAk6GAJ7GAkxIAJyIA0zIAJXJAkYJArU1AQV1A0W1Ar42A062AQ72A",
    ];
    auto parts = rows.map!(row => row.chunks(4).map!(part => part.to!string).array).array;
    string[] colliding = cartesianProduct(parts[3], parts[2], parts[1], parts[0]).map!(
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
        immutable Duration spent = MonoTime.currTime - start;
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
    Function again = patient.load(compile(`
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
    auto numbers = plain.newTable();
    scope (exit)
        numbers.release();
    numbers.set("list", new int[600]);
    foreach (_; 0 .. 2)
    {
        enforce(numbers.get!(int[])("list").length == 600);
        Thread.sleep(25.msecs);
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
        Thread.sleep(40.msecs);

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
        string part = uniform(0, 2, random) && subject.length
            ? subject[uniform(0, $, random) .. $] : text(uniform(0, 600, random));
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

version (unittest)
{
    @ScriptClass(Ownership.scriptOwned) private final class Shape
    {
        @Expose @Query Value get(string name, int part = 0)
        {
            require(name == "size", Failure.argument, "Unknown field");
            return Value(3.0 + part);
        }

        @Expose Value either(string name)
        {
            return Value(name.length + 0.0);
        }

        @Expose Value either(string name, int index)
        {
            return Value(index + 0.0);
        }

        @Expose @property int size()
        {
            return 3;
        }
    }

    private int doubled(int value)
    {
        return value * 2;
    }
}

// A host narrows the declaration of a method. Dispatch and validation stay the ones of D.
unittest
{
    import std.algorithm : canFind;
    import std.exception : assertThrown, enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!Shape();
    enforce(vm.api.definitions.canFind(
            "read get: (self: Shape, name: string, part: number?) -> unknown"));
    vm.refine("Shape", "get", (ref Declaration d) {
        auto general = d;
        auto exact = d.snapshot();
        exact.type = apiType!double;
        exact.parameters[0].type = ApiType.literal("size");
        d.overloads = [exact, general];
    });

    vm.refine("Shape", "either", (ref Declaration d) {
        foreach (ref Declaration alternative; d.overloads)
            alternative.type = apiType!double;
    });

    immutable text = vm.api.definitions;
    enforce(text.canFind(`read get: ((self: Shape, name: "size", part: number?) -> number) & `
            ~ `((self: Shape, name: string, part: number?) -> unknown)`), text);
    enforce(text.canFind("read either: ((self: Shape, name: string) -> number) & "
            ~ "((self: Shape, name: string, index: number) -> number)"), text);

    // Anything but a type is a contract of the method itself.
    void delegate(ref Declaration)[] edits = [
        (ref Declaration d) { d.parameters = null; }, (ref Declaration d) {
            d.parameters[0].name = "other";
        }, (ref Declaration d) { d.parameters[1].optional = false; },
        (ref Declaration d) { d.query = false; }, (ref Declaration d) {
            d.suspends = true;
        }, (ref Declaration d) { d.capability = "none"; }, (ref Declaration d) {
            d.name = "take";
        }, (ref Declaration d) { d.type = apiType!(Returns!(int, int)); },
        (ref Declaration d) { d.overloads[0].parameters = null; }
    ];
    foreach (edit; edits)
        assertThrown!LuauException(vm.refine("Shape", "get", edit));
    assertThrown!LuauException(vm.refine("Shape", "size", (ref Declaration d) {}));
    assertThrown!LuauException(vm.refine("Missing", "get", (ref Declaration d) {}));
    enforce(vm.api.definitions == text);

    vm.registerFunction("shape", () => new Shape);
    vm.execute(q{
        local value = shape()
        assert(value:get("size") == 3 and value:get("size", 2) == 5)
        assert(not pcall(value.get, value, "other") and not pcall(value.get, value, 1))
        assert(value:either("ab") == 2 and value:either("ab", 7) == 7)
    }, "refined");
    assertThrown!LuauException(vm.refine("Shape", "get", (ref Declaration d) {}));
}

// A function without captures binds like a delegate.
unittest
{
    import std.exception : assertThrown, enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.registerFunction("doubled", &doubled);
    vm.registerFunction("joined", (string a, string b) => a ~ b);
    vm.registerFunction("still", function() => 4, true);
    enforce(vm.execute!string("return joined(tostring(doubled(4)), tostring(still()))",
            "functions") == "84");
    enforce(vm.api.definitions.length && !vm.execute!bool("return (pcall(doubled, 'a'))", "typed"));
    auto unset = new VM;
    scope (exit)
        unset.close();
    int function() missing;
    assertThrown!LuauException(unset.registerFunction("missing", missing));
}

version (unittest)
{
    @ScriptValue @Description("An amount of money.\nIt never rounds.") private struct Price
    {
        @Expose @ReadOnly int cents;

        @Constructor @Description("Converts whole units.") static Price of(int units)
        {
            return Price(units * 100);
        }
    }

    @Description("Adds two prices.") private Price sum(Price a, Price b)
    {
        return Price(a.cents + b.cents);
    }
}

// The declarations carry the descriptions of a type, an operator and a constructor.
unittest
{
    import std.algorithm : canFind;
    import std.exception : enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!Price();
    vm.registerOperator!(Price, sum)("__add");
    vm.exportType!Price();
    immutable text = vm.api.definitions;
    foreach (expected; [
        "--- An amount of money.\n--- It never rounds.\ndeclare extern type Price with\n",
        "    --- Adds two prices.\n    function __add(self, other: Price): Price\n",
        "    --- Converts whole units.\n    read new: (units: number) -> Price"
    ])
        enforce(text.canFind(expected), text);
    enforce(vm.execute!int("return (Price.new(2) + Price.new(3)).cents", "prices") == 500);
}

version (unittest)
{
    @ScriptRecord @Description("A ray that touched something.") private struct Hit
    {
        @Description("Tells the results apart.") enum kind = "hit";
        @Description("In studs.\nNever negative.") double distance;
        Nullable!Ticket ticket;
        SumType!(string, int[], typeof(null)) note;
    }

    @ScriptRecord private struct Miss
    {
        enum kind = "miss";
        string reason;
        static immutable shared_ = "a variable is no field";
        enum version_ = 3;
    }

    private alias Cast = SumType!(Hit, Miss);

    /// A record that contains itself.
    @ScriptRecord private struct Branch
    {
        string name;
        Branch[] children;
    }

    private enum Side
    {
        left,
        right
    }

    private struct Elsewhere
    {
        @ScriptRecord static struct Miss
        {
            int other;
        }
    }
}

// A closed choice crosses as a union. The value, the class or a constant of the record decides.
unittest
{
    import std.algorithm : canFind;
    import std.exception : assertThrown, enforce;

    alias Any = SumType!(typeof(null), bool, double, string, Side, Dial,
            Ticket, Money, int[], Buffer);
    static assert(!__traits(compiles, apiType!Any)); // a string can be a label of the enum
    alias Many = SumType!(bool, double, Side, Dial, Ticket, Money, int[], Buffer, typeof(null));

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!Dial();
    vm.register!Ticket();
    vm.register!Money();
    vm.register!Side();
    vm.setGlobal("dial", new Dial);
    vm.registerFunction("ticket", () => new Ticket);
    vm.registerFunction("money", () => Money(5));
    // An enum converts to a number, so its handler comes first.
    vm.registerFunction("classify",
            (Many value) => value.match!((typeof(null) _) => "nil",
                (Side side) => side == Side.left ? "left" : "right", (bool _) => "boolean",
                (double _) => "number", (Dial _) => "dial", (Ticket _) => "ticket",
                (Money _) => "money", (int[] _) => "list", (Buffer _) => "buffer"));
    vm.registerFunction("same", (Many value) {
        value.match!((ref Buffer buffer) { buffer = buffer.retain(); }, (ref _) {
        });
        return transfer(value);
    });
    vm.registerFunction("cast", (double distance) => distance < 0
            ? Cast(Miss("behind")) : Cast(Hit(distance,
                Nullable!Ticket(new Ticket), typeof(Hit.note)([1, 2]))));
    vm.registerFunction("describe",
            (Cast value) => value.match!((Hit hit) => hit.note.match!((typeof(null) _) => "nothing",
                (string text) => text, (int[] list) => "list"), (Miss miss) => miss.reason));
    vm.registerFunction("each", (Cast[] list) => list.length);
    vm.registerFunction("grow", (Branch tree) => tree);
    vm.registerFunction!overloaded("pick");

    immutable before = vm.referenceCount;
    vm.execute(q{
        assert(classify() == "nil" and classify(nil) == "nil" and classify(true) == "boolean")
        assert(classify(2) == "number" and classify("left") == "left" and classify("right") == "right")
        assert(classify(dial) == "dial" and classify(ticket()) == "ticket" and classify(money()) == "money")
        assert(classify({ 1, 2 }) == "list" and classify(buffer.create(1)) == "buffer")
        for _, value in { true, 2, "left", dial, ticket(), buffer.create(1) } do
            assert(same(value) == value)
        end
        assert(same(nil) == nil and same({ 4 })[1] == 4)
        for _, bad in { "middle", print, { "a" }, Vector } do
            assert(not pcall(classify, bad))
        end

        local hit = cast(3)
        assert(hit.kind == "hit" and hit.distance == 3 and hit.ticket.number == 7 and hit.note[2] == 2)
        assert(table.isfrozen(hit) and hit.reason == nil and cast(-1).reason == "behind")
        assert(cast(-1).shared_ == nil and cast(-1).version_ == nil)
        assert(describe(hit) == "list" and describe(cast(-1)) == "behind")
        assert(describe({ kind = "hit", distance = 1 }) == "nothing")
        assert(describe({ kind = "hit", distance = 1, note = "text" }) == "text")
        assert(each({ hit, { kind = "miss", reason = "x" } }) == 2)
        for _, bad in {
            {}, { kind = "other" }, { kind = 1 }, { kind = "hit" }, { kind = "miss", distance = 1 },
            { distance = 1 }, { kind = "miss", reason = "x", extra = 1 }, { reason = "x" }, 3
        } do
            assert(not pcall(describe, bad))
        end
        local ok, reason = pcall(describe, { kind = "other" })
        assert(reason.code == "argument" and reason.message == "Argument 1: expected Hit | Miss")

        assert(grow({ name = "a", children = { { name = "b", children = {} } } }).children[1].name == "b")
        assert(pick({ kind = "hit", distance = 1 }) == 1 and pick({ kind = "miss", reason = "" }) == 2)
        assert(pick("text") == 3 and pick(7) == 4 and pick(nil) == 4 and not pcall(pick, { kind = "x" }))
    }, "unions");
    vm.collect();
    enforce(vm.referenceCount == before);

    immutable text = vm.api.definitions;
    foreach (expected; [
        "--- A ray that touched something.\nexport type Hit = {\n    --- Tells the results apart.\n"
        ~ "    read kind: \"hit\",\n    --- In studs.\n    --- Never negative.\n    read distance: number,\n"
        ~ "    read ticket: (Ticket)?,\n    read note: (string | {read [number]: number} | nil),\n}\n",
        "export type Miss = {\n    read kind: \"miss\",\n    read reason: string,\n}\n",
        "export type Branch = {\n    read name: string,\n    read children: {read [number]: Branch},\n}\n",
        "declare cast: (arg1: number) -> (Hit | Miss)\n",
        "declare each: (arg1: {(Hit | Miss)}) -> number\n"
    ])
        enforce(text.canFind(expected), text);
    enforce(vm.api.markdown.canFind("## Hit\n\nA record. A ray that touched something."),
            vm.api.markdown);
    enforce(vm.api.json.canFind(`"id": "@global\/Hit"`));

    // A name means one type.
    auto other = new VM;
    scope (exit)
        other.close();
    other.registerFunction("first", () => Miss("x"));
    other.registerFunction("again", (Miss[] list) {});
    assertThrown!LuauException(other.registerFunction("second", () => Elsewhere.Miss(1)));
}

version (unittest)
{
    @ScriptValue private struct Money
    {
        @Expose @ReadOnly int amount;
    }

    @Expose private int overloaded(Hit hit)
    {
        return 1;
    }

    @Expose private int overloaded(Miss miss)
    {
        return 2;
    }

    @Expose private int overloaded(string text)
    {
        return 3;
    }

    @Expose private int overloaded(SumType!(typeof(null), double) value)
    {
        return 4;
    }
}

version (unittest)
{
    @ScriptClass(Ownership.hostOwned) private class Lamp
    {
        int uses;
        @Expose int level;
        @Expose @Query int twice(int value)
        {
            return value * 2;
        }

        @Expose string mix(string text)
        {
            return text;
        }

        @Expose int mix(int first, int second)
        {
            return first + second;
        }

        @Expose @Capability("none") void hidden()
        {
        }
    }

    @ScriptClass(Ownership.hostOwned) private final class Lantern : Lamp
    {
        @Expose int own()
        {
            return ++uses;
        }
    }

    /// A member that holds a function.
    @ScriptClass(Ownership.hostOwned) private final class Holder
    {
        @Expose Value action;
        @Expose int plain()
        {
            return 1;
        }
    }

    @ScriptCodec!EvenCodec private struct Even
    {
        int value;
    }

    private struct EvenCodec
    {
        alias Wire = int;
        static int encode(Even even)
        {
            return even.value;
        }

        static Even decode(int value)
        {
            if (value % 2)
                throw new LuauException(Failure.argument, "Odd", "odd");
            return Even(value);
        }
    }

    @ScriptRecord private struct Page(T, int size = 0)
    {
        T[] items;
        Nullable!T next;
    }

    @ScriptName("Entry") @ScriptRecord private struct Renamed(K, V)
    {
        K key;
        V value;
    }
}

// A method call finds the method without asking for the member first.
unittest
{
    import std.exception : enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!(Lamp, Lantern, Holder, Money, Ticket)();
    auto lamp = new Lamp, lantern = new Lantern, holder = new Holder, gone = new Lamp;
    vm.setGlobal("lamp", lamp);
    vm.setGlobal("lantern", lantern);
    vm.setGlobal("holder", holder);
    vm.setGlobal("gone", gone);
    vm.registerFunction("money", () => Money(4));
    vm.registerFunction("revoke", () { vm.invalidate(gone); });
    vm.execute(q{
        assert(lamp:twice(4) == 8 and lamp.twice(lamp, 5) == 10 and lantern:twice(6) == 12)
        assert(lamp:mix("a") == "a" and lamp:mix(1, 2) == 3)
        assert(lantern:own() == 1 and lantern:own() == 2 and holder:plain() == 1)
        lamp.level = 3
        assert(lamp.level == 3)
        local function refused(text, fn)
            local ok, reason = pcall(fn)
            assert(not ok and string.find(tostring(reason), text, 1, true), tostring(reason))
        end
        refused("Lamp has no member missing", function() lamp:missing() end)
        refused("Lamp has no member levle. Did you mean level?", function() return lamp.levle end)
        refused("Lamp has no member Level. Did you mean level?", function() lamp.Level = 3 end)
        refused("Lamp has no member twise. Did you mean twice?", function() lamp:twise(1) end)
        refused("Lamp has no member hidden", function() lamp:hidden() end)
        refused("Lamp has no member color", function() return lamp.color end)
        refused("Lamp has no member color", function() lamp.color = 1 end)
        refused("Lamp.twice is read-only", function() lamp.twice = 1 end)
        refused("Money.amount is read-only", function() money().amount = 1 end)
        refused("Money has no member size", function() return money().size end)
        refused("Lamp.twice needs a Lamp before the arguments. Call it with a colon", function() lamp.twice(4) end)
        refused("Lamp has no member own", function() lamp:own() end)
        refused("attempt to call a number value", function() lamp:level() end)
        refused("Lantern.own needs a Lantern before the arguments. Call it with a colon", function() lantern.own(lamp) end)
        assert(lamp.twice(lantern, 3) == 6)
        assert(gone:twice(1) == 2)
        revoke()
        refused("Invalid native object", function() gone:twice(1) end)
        -- A function in a member can wait like any other.
        holder.action = function(self, value)
            return coroutine.yield(value)
        end
        local work = coroutine.wrap(function() return holder:action(5) end)
        assert(work() == 5 and work(6) == 6)
        assert(getmetatable(lamp) == "protected" and money().amount == 4)
    }, "methods");
    enforce(lantern.uses == 2);
}

// An error names the argument, the part of it that does not fit and what would.
unittest
{
    import std.exception : assertThrown;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!(Lamp, Ticket)();
    vm.register!Side();
    vm.setGlobal("lamp", new Lamp);
    static Declaration manual()
    {
        return Declaration.function_("manual", ApiType(TypeKind.pack),
                Parameter("lamp", apiType!Lamp), Parameter("count", apiType!int));
    }

    vm.registerFunction(manual, (CallContext call) {
        call.argument(0).read!Lamp;
        call.argument(1).read!int;
    });
    vm.registerFunction!cast_("cast");
    vm.registerFunction!mixed("mixed");
    vm.registerFunction!parts("parts");
    vm.registerFunction!codec("codec");
    vm.registerFunction!overloaded("pick");
    vm.registerFunction("unnamed", (int number, bool flag) {});
    vm.registerFunction("nothing", () {});
    vm.registerFunction("ticket", () => new Ticket);
    vm.execute(q{
        local function refused(expected, fn, ...)
            local ok, reason = pcall(fn, ...)
            assert(not ok and reason.code == "argument" and reason.message == expected, reason.message)
        end
        refused("Argument h: expected Hit | Miss", cast, 3)
        refused("Argument h: expected Hit | Miss", cast, { kind = "other" })
        refused("Argument h: missing value. Expected Hit | Miss", cast)
        refused("Argument h: missing record field distance. Expected Hit | Miss", cast, { kind = "hit" })
        refused("Argument h: unknown record field speed. Expected Hit | Miss", cast,
            { kind = "miss", reason = "", speed = 1 })
        refused("Argument h, field distance: expected number", cast, { kind = "hit", distance = "far" })
        refused("Argument h, field note: expected string | {number} | nil", cast,
            { kind = "hit", distance = 1, note = true })
        refused("Argument h, field note, item 2: expected an integer from -2147483648 to 2147483647", cast,
            { kind = "hit", distance = 1, note = { 1, 2.5 } })

        refused("Argument side: unknown enum member. Expected \"left\" | \"right\"", mixed, "up", lamp, {})
        refused("Argument side: expected string", mixed, 1, lamp, {})
        refused("Argument lamp: expected Lamp", mixed, "left", 1, {})
        refused("Argument lamp: expected Lamp", mixed, "left", ticket(), {})
        refused("Argument tree: expected Branch", mixed, "left", lamp, 1)
        refused("Argument tree, field children, item 1: expected Branch", mixed, "left", lamp,
            { name = "a", children = { 1 } })
        refused("Argument limit: expected an integer from 0 to 255", mixed, "left", lamp,
            { name = "", children = {} }, 256)
        refused("Argument ratio: expected a finite number", parts, 0 / 0)
        refused("Argument prices, key tea: expected number", parts, 1, { tea = "x" })
        refused("Argument prices: expected {[string]: number}", parts, 1, 5)
        refused("Argument text: invalid UTF-8. Expected string", parts, 1, {}, "\xff")

        refused("Argument 1: expected number", unnamed, "a", true)
        refused("Argument 2: expected boolean", unnamed, 1, 1)
        refused("Expected at most 2 arguments, got 3", unnamed, 1, true, 3)
        refused("Expected no arguments, got 1", nothing, 1)
        refused("Argument value: expected number", lamp.twice, lamp, "x")
        refused("Expected at most 1 argument, got 2", lamp.twice, lamp, 1, 2)
        refused("The arguments fit no overload. Expected (text: string) | (first: number, second: number)",
            lamp.mix, lamp, true)
        refused("Property level: expected number", function() lamp.level = "high" end)
        refused("Argument count: expected number", manual, lamp, "x")
        refused("Argument lamp: expected Lamp", manual, 1, 1)
        refused("The arguments do not fit. Expected (lamp: Lamp, count: number)", manual, lamp)

        -- What a codec says stays as it is.
        local ok, reason = pcall(codec, 3)
        assert(not ok and reason.code == "odd" and reason.message == "Odd")
        refused("Argument even: expected number", codec, "x")
        assert(codec(4) == 4)
    }, "refusals");

    // What the host failed to read says nothing about the next argument.
    assertThrown!LuauException(vm.execute!(int[])("return { 1, 'a' }", "host"));
    vm.execute(q{
        local ok, reason = pcall(unnamed, "a", true)
        assert(reason.message == "Argument 1: expected number", reason.message)
    }, "after");
}

// Printing shows what a value is and runs nothing of the script.
unittest
{
    import std.exception : enforce;

    VMOptions options;
    string[] lines;
    options.logSink = (line) { lines ~= line; };
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    vm.register!(Lamp, Lantern, Money)();
    vm.setGlobal("lamp", new Lamp);
    Lamp lantern = new Lantern;
    vm.setGlobal("lantern", lantern);
    vm.registerFunction("money", () => Money(4));
    vm.registerFunction("refuse", delegate() {
        throw new LuauException(Failure.permission, "Not yours");
    });
    vm.execute(q{
        print(select(2, pcall(refuse)))
        print(vector.create(1, -2.5, 0.1), 0.1, true, nil, "text")
        assert(tostring(vector.create(1, -2.5, 0.1)) == "1, -2.5, 0.10000000149011612")
        local touched = false
        local loud = setmetatable({}, {
            __tostring = function() touched = true return "loud" end,
            __type = "null",
            __index = function() touched = true end
        })
        print({}, loud, print, function() end, coroutine.create(print), buffer.create(1))
        assert(not touched)
        print(lamp, lantern, money())
    }, "print");
    enforce(lines == [
        "Not yours", "1, -2.5, 0.10000000149011612\t0.1\ttrue\tnil\ttext",
        "table\ttable\tfunction\tfunction\tthread\tbuffer", "Lamp\tLantern\tMoney"
    ], lines[$ - 1]);
}

// Instances of one record template have names of their own.
unittest
{
    import std.algorithm : canFind;
    import std.exception : enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!Ticket();
    vm.registerFunction("texts", () => Page!string(["a"], Nullable!string("b")));
    vm.registerFunction("numbers", () => Page!int([1]));
    vm.registerFunction("sized", () => Page!(int, -3)([2]));
    vm.registerFunction("nested", () => Page!(Page!int)([Page!int([3])]));
    vm.registerFunction("lists", (Page!(int[]) a, Page!(int[][]) b,
            Page!(int[string]) c, Page!(SumType!(Hit, Miss)) d, Page!Ticket e, Page!(int[2]) f) {
    });
    vm.registerFunction("renamed", () => Renamed!(string, bool)("x", true));
    immutable text = vm.api.definitions;
    foreach (expected; [
        "export type Page_string_0 = {\n    read items: {read [number]: string},\n    read next: (string)?,\n}",
        "declare numbers: () -> Page_int_0\n",
        "declare sized: () -> Page_int_minus3\n",
        "read items: {read [number]: Page_int_0},",
        "declare nested: () -> Page_Page_int_0_0\n", "arg1: Page_int_list_0,",
        "arg2: Page_int_list_list_0,", "arg3: Page_string_to_int_0,",
        "arg4: Page_Hit_or_Miss_0,", "arg5: Page_Ticket_0,",
        "arg6: Page_int_list2_0)", "declare renamed: () -> Entry_string_bool\n"
    ])
        enforce(text.canFind(expected), expected ~ "\n" ~ text);
    vm.execute(q{
        assert(texts().next == "b" and numbers().items[1] == 1 and nested().items[1].items[1] == 3)
        local ok, reason = pcall(lists, { items = 1 })
        assert(string.find(reason.message, "Argument 1, field items: expected {{number}}", 1, true), reason.message)
    }, "templates");
}

version (unittest)
{
    private void cast_(Cast h)
    {
    }

    private void mixed(Side side, Lamp lamp, Branch tree, ubyte limit = 1)
    {
    }

    private void parts(double ratio, int[string] prices, string text = "")
    {
    }

    private Even codec(Even even)
    {
        return even;
    }
}

// A context is good for its own call. Its frame serves later calls, and the old context does not.
unittest
{
    import std.exception : collectException, enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    CallContext saved;
    Borrowed borrowed;
    Function script;
    static bool expired(lazy void work)
    {
        LuauException failure = collectException!LuauException(work);
        return failure && failure.diagnostic.kind == Failure.invalidReference;
    }

    Declaration contract(string name)
    {
        return Declaration.function_(name, apiType!double, Parameter("value", apiType!double));
    }

    vm.registerFunction(contract("keep"), (CallContext call) {
        saved = call;
        borrowed = call.argument(0);
        call.append(borrowed.read!int + call.length);
    });
    vm.registerFunction(contract("probe"), (CallContext call) {
        // The frame is in use again, for another call.
        enforce(expired(saved.length) && expired(saved.argument(0)) && expired(saved.append(1)));
        enforce(expired(borrowed.read!int));
        call.append(call.argument(0).read!int);
    });
    vm.registerFunction(contract("nested"), (CallContext call) {
        immutable level = call.argument(0).read!int;
        auto outer = call;
        if (level)
            enforce(script.call!int(level - 1) == level - 1);
        // An inner call leaves the outer context alone.
        enforce(outer.length == 1 && outer.argument(0).read!int == level);
        call.append(level);
    });
    vm.registerFunction(contract("inside"), (CallContext call) {
        saved = call;
        enforce(script.call!int(-1) == 1);
        call.append(1);
    });
    vm.registerFunction(contract("refused"), (CallContext call) {
        enforce(expired(saved.length));
        call.append(1);
    });
    vm.registerFunction(contract("shared_"), (CallContext call) {
        Exception[3] seen;
        auto thread = new Thread({
            seen[0] = collectException!LuauException(call.length);
            seen[1] = collectException!LuauException(call.argument(0));
            seen[2] = collectException!LuauException(call.append(1));
        });
        thread.start();
        thread.join();
        foreach (Exception refusal; seen)
            enforce(refusal && refusal.msg == "Wrong VM thread");
        call.append(call.argument(0).read!int);
    });
    auto unused = CallContext.init;
    enforce(expired(unused.length) && expired(saved.length));
    script = vm.execute!Function(
            "return function(value) return if value < 0 then refused(0) else nested(value) end",
            "script");
    scope (exit)
        script.release();
    enforce(vm.execute!int("return keep(4)", "keep") == 5);
    enforce(expired(saved.length) && expired(borrowed.read!int));
    enforce(vm.execute!int("return probe(3)", "probe") == 3);
    enforce(vm.execute!int("return nested(5)", "nested") == 5);
    // Another thread cannot use a context, not even while its call runs.
    enforce(vm.execute!int("return shared_(6)", "shared") == 6);
    // While a call inside it runs, the outer context is out of reach.
    enforce(vm.execute!int("return inside(0)", "inside") == 1);

}

version (unittest)
{
    @ScriptRecord private struct Survey
    {
        enum string kind = "reading";
        double[] values;
        string label;
        Nullable!int limit;
        int[string] marks;
    }

    private Survey sampleSurvey()
    {
        import std.conv : to;

        Survey reading;
        reading.label = "north";
        foreach (i; 0 .. 300)
            reading.values ~= i * 2;
        foreach (int i; 0 .. 80)
            reading.marks["mark" ~ i.to!string] = i;
        return reading;
    }
}

// Records, lists and maps cross whole, in more than one batch, and arrive frozen inside a record.
unittest
{
    import std.conv : to;
    import std.exception : enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.registerFunction("reading", () => sampleSurvey());
    vm.registerFunction("numbers", (int count) {
        double[] list;
        foreach (i; 0 .. count)
            list ~= i + 1;
        return list;
    });
    vm.registerFunction("texts", (int count) {
        string[] list;
        foreach (i; 0 .. count)
            list ~= (i + 1).to!string;
        return list;
    });
    vm.registerFunction("nested", () => [[1, 2], [], [3]]);
    vm.registerFunction("index", () => ["a": [1], "b": []]);
    vm.registerFunction("empty", () => (int[string]).init);
    vm.registerFunction("wide", () => [long.max]);
    vm.registerFunction("sum", (Survey reading) {
        double total = 0;
        foreach (value; reading.values)
            total += value;
        return total + reading.marks.length + (reading.limit.isNull ? 0 : 1);
    });
    vm.execute(`
        local r = reading()
        assert(r.kind == "reading" and r.label == "north" and r.limit == nil and #r.values == 300)
        assert(table.isfrozen(r) and table.isfrozen(r.values) and table.isfrozen(r.marks))
        for i, value in r.values do assert(value == (i - 1) * 2) end
        local marks = 0
        for name, value in r.marks do
            marks += 1
            assert(name == "mark" .. value)
        end
        assert(marks == 80 and sum(r) == 89780)
        for _, count in { 0, 1, 127, 128, 129, 256, 257, 1000 } do
            local list, words = numbers(count), texts(count)
            assert(#list == count and #words == count and not table.isfrozen(list))
            for i = 1, count do assert(list[i] == i and words[i] == tostring(i)) end
            table.insert(list, 1)
            assert(#list == count + 1)
        end
        local deep = nested()
        assert(#deep == 3 and deep[1][2] == 2 and #deep[2] == 0 and deep[3][1] == 3)
        assert(index().a[1] == 1 and #index().b == 0 and next(empty()) == nil)
        assert(not pcall(wide))

        local function refused(expected, value)
            local ok, reason = pcall(sum, value)
            assert(not ok and string.find(reason.message, expected, 1, true), tostring(reason))
        end
        local base = { kind = "reading", values = { 1 }, label = "", marks = {} }
        assert(sum(base) == 1)
        local function with(key, value)
            local copy = table.clone(base) :: any
            copy[key] = value
            return copy
        end
        assert(sum(with("limit", 2)) == 2)
        refused("Argument 1: unknown record field extra", with("extra", 1))
        refused("Argument 1: unknown record field a\u{FFFD}.", with("a\xFFb", 1))
        refused("Argument 1: unknown record field with this key", with(1, 1))
        refused("Argument 1: unexpected value of kind", with("kind", "other"))
    `, "records");
    enforce(lua_gettop(vm.state) == 0);
}

// Wherever memory ends, the caller learns so, no handle stays behind and the VM still works.
unittest
{
    import std.conv : to;
    import std.exception : enforce;

    static void exhaust(T)(T delegate() source, string check)
    {
        size_t failures;
        for (size_t ordinal = 1;; ++ordinal)
        {
            auto vm = new VM;
            scope (exit)
                vm.close();
            vm.registerFunction("source", source);
            Function call = vm.execute!Function(
                    "return function() local v = source() " ~ check ~ " end", "source");
            scope (exit)
                call.release();
            immutable references = vm.stats.references;
            // No free slot is left in the pages of the heap, so each new object asks for one.
            Function filler = vm.execute!Function(`
                local kept = {}
                return function()
                    for i = 1, 4000 do kept[i] = { i, tostring(i), { a = i } } end
                    return #kept
                end
            `, "filler");
            scope (exit)
                filler.release();
            filler.call!int();

            immutable target = mx_attempts(vm.state) + ordinal;
            vm.failGrowth(target);
            bool failed;
            try
                call.call!void();
            catch (LuauException cause)
            {
                failed = true;
                enforce(cause.diagnostic.kind == Failure.limit, cause.msg);
            }
            immutable reached = mx_attempts(vm.state) >= target;
            vm.failGrowth(0);
            enforce(failed == reached && lua_gettop(vm.state) == 0);
            enforce(vm.stats.references == references + 1);
            call.call!void();
            if (!reached)
                break;
            ++failures;
        }
        enforce(failures >= 2);
    }

    exhaust(() => sampleSurvey(), "assert(#v.values == 300 and v.marks.mark79 == 79)");
    exhaust(() {
        double[] list;
        foreach (i; 0 .. 300)
            list ~= i;
        return list;
    }, "assert(#v == 300)");
    exhaust(() {
        string[] list;
        foreach (int i; 0 .. 300)
            list ~= "text" ~ i.to!string;
        return list;
    }, "assert(v[300] == 'text299')");
}

// One conversion copies no more than the limits allow, whichever way the table is built.
unittest
{
    import std.exception : collectException, enforce;

    VMOptions options;
    options.limits.elements = 600;
    options.limits.conversionDepth = 3;
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    Function check = vm.execute!Function("return function(v) return true end", "check");
    scope (exit)
        check.release();
    bool refused(T)(T value)
    {
        LuauException failure = collectException!LuauException(check.call!bool(value));
        enforce(lua_gettop(vm.state) == 0);
        return failure && failure.diagnostic.kind == Failure.limit;
    }

    enforce(!refused(new double[200]) && refused(new double[601]) && refused(sampleSurvey()));
    enforce(refused([[[[1]]]]) && refused([[[1, 2]]]) && !refused([[1, 2]]));
}

// A refused registration names what it was about.
unittest
{
    import std.algorithm : canFind;
    import std.exception : collectException, enforce;

    static void refused(string expected, void delegate(VM) work)
    {
        auto vm = new VM;
        scope (exit)
            vm.close();
        LuauException failure = collectException!LuauException(work(vm));
        enforce(failure && failure.msg.canFind(expected), failure ? failure.msg : expected);
    }

    refused("Duplicate global twice", (vm) {
        vm.setGlobal("twice", 1);
        vm.setGlobal("twice", 2);
    });
    refused("Reserved global math", (vm) => vm.setGlobal("math", 1));
    refused("Reserved Luau keyword: end", (vm) => vm.setGlobal("end", 1));
    refused("Invalid export name: a-b", (vm) => vm.setGlobal("a-b", 1));
    refused("Duplicate class Lamp", (vm) {
        vm.register!Lamp();
        vm.register!Lamp();
    });
    refused("Unregistered class", (vm) => vm.setGlobal("lamp", new Lamp));
    refused("The VM is sealed. Register late before the first load", (vm) {
        vm.seal();
        vm.setGlobal("late", 1);
    });
    refused("The VM is sealed. Register Lamp before the first load", (vm) {
        vm.seal();
        vm.register!Lamp();
    });
    refused("Shape Reading needs the registered script-owned class Reading",
            (vm) => vm.registerShape!Reading("Reading", "", null));
    refused("Shape Other needs a base", (vm) {
        vm.register!Reading();
        vm.registerShape!Reading("Other", "", null);
    });
    refused("Shape Other extends Missing, which is not a shape of Reading", (vm) {
        vm.register!Reading();
        vm.registerShape!Reading("Other", "Missing", null);
    });
    refused("Duplicate member Reading.level", (vm) {
        auto level = ManualBinding(Declaration.property("level",
            apiType!double), (CallContext call) {});
        vm.register!Reading();
        vm.registerShape!Reading("Reading", "", [level, level]);
    });
    refused("Reading.level is writable and has no write handler", (vm) {
        vm.register!Reading();
        vm.registerShape!Reading("Reading", "", [
            ManualBinding(Declaration.property("level", apiType!double, true), (CallContext call) {
            })
        ]);
    });
    refused("No edit for Shape.get", (vm) {
        vm.register!Shape();
        vm.refine("Shape", "get", null);
    });

    auto missing = ApiType.named("Missing");
    auto user = ManualBinding(Declaration.function_("find", apiType!int,
            Parameter("place", ApiType.record([ApiField("at", missing)]))), (CallContext call) {
    });
    refused("Unregistered type Missing in find", (vm) {
        vm.registerFunction(user.declaration, user.invoke);
        vm.seal();
    });
    refused("Unregistered type Missing in places.find", (vm) {
        vm.registerNamespace("places", [user]);
        vm.seal();
    });
    refused("Unregistered type Missing in Reading.place", (vm) {
        auto place = ManualBinding(Declaration.property("place", missing), (CallContext call) {
        });
        vm.register!Reading();
        vm.registerShape!Reading("Reading", "", [place]);
        vm.seal();
    });
    refused("Unregistered type Lamp in Wrapped_Lamp", (vm) {
        vm.registerFunction("wrap", (Wrapped!Lamp holder) {});
        vm.seal();
    });
    refused("No handler for nothing",
            (vm) => vm.registerFunction(Declaration.function_("nothing", apiType!int), null));
}

version (unittest)
{
    private enum Season
    {
        spring,
        autumn
    }

    /// Two members of one value, so only a codec can carry this enum.
    @ScriptCodec!LevelCodec private enum Level
    {
        low = 1,
        least = 1,
        high = 9
    }

    private struct LevelCodec
    {
        alias Wire = int;
        static int encode(Level level)
        {
            return cast(int) level * 10;
        }

        static Level decode(int wire)
        {
            if (wire != 10 && wire != 90)
                throw new LuauException(Failure.argument, "No such level", "level");
            return cast(Level)(wire / 10);
        }
    }

    @ScriptCodec!SpanCodec private struct Span
    {
        double from, to;
    }

    private struct SpanCodec
    {
        alias Wire = double[];
        static double[] encode(const Span span)
        {
            return [span.from, span.to];
        }

        static Span decode(double[] wire)
        {
            return Span(wire[0], wire[1]);
        }
    }

    @ScriptValue private struct Coin
    {
        @Expose int worth;
    }

    @ScriptClass(Ownership.scriptOwned) private final class Gadget
    {
        @Expose Level level = Level.high;
        private Level[] seen;

        @Expose @property const(Level)[] levels()
        {
            return seen;
        }

        @Expose @property void levels(in Level[] list)
        {
            seen = list.dup;
        }
    }

    @ScriptRecord private struct Note
    {
        string text;
        int[] marks;
    }

    /// The handles arrive before or after the number.
    @ScriptRecord private struct Parcel
    {
        Table a, b;
        int count;
        Table c, d;
    }

    /// A record with one field of any type.
    @ScriptRecord private struct Wrapped(T)
    {
        T value;
    }

    private struct Unlisted
    {
    }

    /// Send a value to a script and take it back in every place where a binding converts one: a
    /// parameter, a result, an item of a list and a field of a record.
    private void roundTrip(T, bool listed = true)(T sample, bool delegate(T,
            T) same = (a, b) => a == b)
    {
        import std.exception : enforce;

        auto vm = new VM;
        scope (exit)
            vm.close();
        vm.register!(Season, Coin, Gadget)();
        int taken;
        void take(T value)
        {
            enforce(same(value, sample), T.stringof);
            ++taken;
        }

        vm.registerFunction("give", () => sample);
        vm.registerFunction("take", &take);
        vm.registerFunction("giveField", () => Wrapped!T(sample));
        vm.registerFunction("takeField", (Wrapped!T holder) {
            take(holder.value);
        });
        vm.execute("take(give()) takeField(giveField()) take(giveField().value)", "single");
        enforce(taken == 3);
        Function echo = vm.execute!Function("return function(value) return value end", "echo");
        scope (exit)
            echo.release();
        take(echo.call!T(sample));

        static if (listed)
        {
            auto other = new VM;
            scope (exit)
                other.close();
            other.register!(Season, Coin, Gadget)();
            other.registerFunction("give", () => [sample, sample]);
            other.registerFunction("take", (T[] values) {
                enforce(values.length == 2);
                foreach (value; values)
                    take(value);
            });
            other.execute("local list = give() assert(#list == 2) take(list) take({ list[2], list[1] })",
                    "list");
            enforce(taken == 8);
        }
    }
}

// Every kind of type crosses in both directions, alone and inside a list and a record.
unittest
{
    roundTrip(true);
    roundTrip(-7);
    roundTrip(2.5);
    roundTrip("açaí");
    roundTrip(ByteString([0, 255, 7]));
    roundTrip(Vector(1, 2, 3));
    roundTrip(Season.autumn);
    roundTrip(Level.high);
    roundTrip(Span(1, 2));
    roundTrip(Coin(5));
    roundTrip(new Gadget);
    roundTrip(Note("a", [1, 2]));
    roundTrip(["a": 1, "b": 2]);
    roundTrip([3, 4]);
    roundTrip!(int[2])([3, 4]);
    roundTrip!(SumType!(int, string, Level[]))(SumType!(int, string, Level[])([
        Level.low
    ]));
    roundTrip!(Nullable!Level, false)(Nullable!Level(Level.low));
    roundTrip!(Nullable!Level, false)(Nullable!Level());
    roundTrip!(SumType!(Season, typeof(null)), false)(SumType!(Season, typeof(null))(null));
    roundTrip!(Value, false)(Value(4.0));
}

// Handles and functions cross too. A handle belongs to one VM, and a function that a script passes only
// lives as long as the call.
unittest
{
    import std.exception : assertThrown, enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    auto table = vm.newTable();
    auto bytes = vm.newBuffer(3);
    scope (exit)
    {
        table.release();
        bytes.release();
    }
    vm.registerFunction("give", () => bytes);
    vm.registerFunction("list", () => [bytes, bytes]);
    vm.registerFunction("field", () => Wrapped!Buffer(bytes));
    vm.registerFunction("take", (Buffer value) => value.length);
    vm.registerFunction("takeList", (Buffer[] values) => values.length + values[1].length);
    vm.registerFunction("takeField", (Wrapped!Buffer holder) => holder.value.length);
    vm.registerFunction("twice", (int delegate(int) step) => step(step(1)));
    vm.registerFunction("adder", (int by) => (int value) => value + by);
    vm.registerFunction("adders", () => [1: delegate int(int value) => value + 1]);
    vm.execute(q{
        assert(take(give()) == 3 and takeList(list()) == 5 and takeField(field()) == 3)
        assert(twice(function(n) return n * 5 end) == 25 and adder(2)(3) == 5 and adders()[1](1) == 2)
    }, "handles");
    Function echo = vm.execute!Function("return function(value) return value end", "echo");
    scope (exit)
        echo.release();
    Table same = echo.call!Table(table);
    scope (exit)
        same.release();
    enforce(same.sameTable(table) && vm.referenceCount == 4);

    // A record that is refused lets go of the handles that were read before.
    foreach (rest; ["", ", count = 'x'", ", count = 1, other = 1"])
    {
        assertThrown!LuauException(vm.execute!Parcel(
                "return { a = {}, b = {}, c = {}, d = {}" ~ rest ~ " }", "parcel"));
        enforce(vm.referenceCount == 4);
    }
}

// An enum with a codec crosses as its wire type, also as a variant, a default and in the declarations.
unittest
{
    import std.algorithm : canFind;
    import std.exception : enforce;

    static string pick(SumType!(Level, string) choice, Level other = Level.high)
    {
        return choice.match!((Level level) => level == Level.low ? "low" : "high",
                (string text) => text) ~ (other == Level.high ? "" : "!");
    }

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!Gadget();
    vm.registerFunction!pick();
    auto gadget = new Gadget;
    vm.setGlobal("gadget", gadget);
    vm.setGlobal("levels", [Level.low, Level.high]);
    vm.execute(`
        assert(pick(10) == "low" and pick(90, 10) == "high!" and pick("x") == "x" and levels[2] == 90)
        assert(gadget.level == 90)
        gadget.level = 10
        gadget.levels = { 10, 90 }
        assert(gadget.level == 10 and #gadget.levels == 2 and gadget.levels[2] == 90)
        local ok, reason = pcall(pick, 11)
        assert(not ok and reason.code == "level" and reason.message == "No such level")
        ok, reason = pcall(function() gadget.levels = { "x" } end)
        assert(not ok and reason.message == "Property levels, item 1: expected number", reason.message)
    `, "codec");
    enforce(gadget.level == Level.low && gadget.seen == [Level.low, Level.high]);
    foreach (expected; [
        "declare pick: (choice: (number | string), other: number?) -> string\n",
        "    level: number\n", "    levels: {number}\n",
        "declare levels: {read [number]: number}\n"
    ])
        enforce(vm.api.definitions.canFind(expected), vm.api.definitions);
    enforce(vm.api.markdown.canFind("Default for `other` is `90`."));
}

// A converted value is new, so a parameter can promise not to change it.
unittest
{
    import std.algorithm : sum;
    import std.exception : enforce;

    static final class Reader
    {
        @Expose double read(in Note note, const(int)[] list,
                immutable(Note)[] fixed, const Nullable!int extra,
                const(char)[] text, const(char[])[] words)
        {
            return note.marks.sum + list.sum + fixed[0].marks.sum + fixed[1].text.length + extra.get(
                    0) + text.length + words[1].length;
        }

        @Expose size_t count(const int[][string] groups, immutable Note note,
                in int[2] pair, const(SumType!(int, string)) choice, in Gadget gadget)
        {
            return groups["a"].length + note.marks.length + pair[1] + choice.match!(
                    value => 1) + (gadget !is null);
        }
    }

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!(Season, Coin, Gadget)();
    auto reader = new Reader;
    vm.registerFunction("read", &reader.read);
    vm.registerFunction("count", &reader.count);
    vm.setGlobal("gadget", new Gadget);
    vm.registerFunction("fixed", delegate immutable(Note)[]() {
        return [immutable(Note)("n", [1])];
    });
    vm.registerFunction("constant", delegate const(Note)() {
        return const(Note)("c", [2, 3]);
    });
    vm.execute(q{
        local note = { text = "ab", marks = { 1, 2 } }
        assert(read(note, { 10 }, { note, note }, nil, "xyz", { "", "four" }) == 3 + 10 + 3 + 2 + 0 + 3 + 4)
        assert(count({ a = { 1, 2 } }, note, { 5, 6 }, "x", gadget) == 2 + 2 + 6 + 1 + 1)
        assert(fixed()[1].text == "n" and constant().marks[2] == 3)
    }, "const");
    Function echo = vm.execute!Function("return function(...) return ... end", "echo");
    scope (exit)
        echo.release();
    immutable list = echo.call!(immutable(int)[])([1, 2]);
    enforce(list == [1, 2]);
    auto pair = echo.call!(Returns!(const(Note), const(char)[]))(Note("a", [4]), "b");
    enforce(pair[0].marks == [4] && pair[1] == "b");
}

// What cannot cross says where it stands and why, before anything is registered.
unittest
{
    static void wrong(int first, Unlisted[] second)
    {
    }

    static immutable(Gadget) frozen()
    {
        return null;
    }

    static const(Gadget) seen()
    {
        return null;
    }

    static void untyped(Table table)
    {
    }

    static void gaps(Nullable!int[] list)
    {
    }

    static void nested(void delegate()[] steps)
    {
    }

    static Wrapped!(Nullable!int[]) sparse()
    {
        return typeof(return).init;
    }

    enum reason(alias fn) = signatureObstacle!(fn, true)();
    static assert(reason!wrong == "wrong, parameter second: Unsupported binding type: Unlisted");
    static assert(
            reason!frozen == "frozen, result: Scripts share this value, so it cannot be immutable: immutable(Gadget)");
    static assert(
            reason!seen == "seen, result: Scripts could change this const value: const(Gadget)");
    static assert(
            reason!gaps == "gaps, parameter list: Nil-bearing values cannot be by-copy table entries: "
            ~ "Nullable!int[]");
    static assert(
            reason!nested == "nested, parameter steps: A function of a script lives as long as the call. Make it"
            ~ " a parameter of its own: void delegate()");
    static assert(reason!untyped.length && !signatureObstacle!(untyped, false)().length);
    static assert(!reason!sparse.length);
}

// A list costs one element for itself and two for each item: its position and its value. Each call has
// a budget of its own, which its other values share.
unittest
{
    import std.exception : collectException, enforce;

    enum items = 50;
    VMOptions options;
    options.limits.elements = 2 * items + 2;
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    // The number is the other value on the way in, and the function on the way out.
    auto take = vm.bind((int[] list, int length) {
        enforce(list.length == length);
    });
    Function pass = vm.execute!Function(
            "return function(take, n) take(table.create(n, 1), n) end", "pass");
    Function ignore = vm.execute!Function("return function(list) end", "ignore");
    scope (exit)
    {
        take.release();
        pass.release();
        ignore.release();
    }
    pass.call(take, items);
    ignore.call(new int[items]);
    foreach (work; [
            () => pass.call(take, items + 1), () => ignore.call(new int[items + 1])
        ])
    {
        LuauException failure = collectException!LuauException(work());
        enforce(failure && failure.diagnostic.kind == Failure.limit);
    }
}

// An object has one owner at a time. Another scope refuses it and does not end it.
unittest
{
    import std.exception : collectException, enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!OwnerTest();
    auto first = vm.objectScope(), second = vm.objectScope();
    auto object = first.adopt(new OwnerTest);
    LuauException refused = collectException!LuauException(second.adopt(object));
    enforce(refused && refused.msg == "OwnerTest already has another owner",
            refused ? refused.msg : null);
    enforce(first.adopt(object) is object && vm.stats.objects == 1);
    second.close();
    enforce(vm.stats.objects == 1);
    first.close();
    enforce(vm.stats.objects == 0);
    auto third = vm.objectScope();
    enforce(third.adopt(object) is object);
    third.close();
}

version (unittest)
{
    /// Arithmetic with overloads, constructors and operators, copied by every use.
    @ScriptValue private struct Distance
    {
        @Expose double metres = 0;
        @Expose @ReadOnly bool exact = true;

        @Constructor this(double metres)
        {
            this.metres = metres;
        }

        @Constructor this(double metres, bool exact)
        {
            this(metres);
            this.exact = exact;
        }

        @Expose @property double kilometres() const
        {
            return metres / 1000;
        }

        @Expose Distance scaled(double factor) const
        {
            return Distance(metres * factor, exact);
        }

        @Expose Distance plus(double more)
        {
            return Distance(metres + more, exact);
        }

        @Expose Distance plus(Distance other)
        {
            return Distance(metres + other.metres, exact);
        }

        @Expose void check() const
        {
            if (metres < 0)
                throw new LuauException(Failure.argument, "Negative distance", "distance");
        }

        @Expose static Distance walk(double hours)
        {
            return Distance(hours * 5000);
        }

        @Expose static string describe(double metres)
        {
            return "number";
        }

        @Expose static string describe(Distance distance)
        {
            return "distance";
        }
    }

    /// Another copied value of the same size.
    @ScriptValue private struct Interval
    {
        @Expose double seconds = 0;
        @Expose bool open;
    }

    /// Never registered in the tests of `tryCopy`.
    @ScriptValue private struct Foreign
    {
        @Expose double unit = 0;
    }

    @ScriptRecord private struct Route
    {
        string name;
        Distance total;
        Distance[] legs;
        Nullable!Distance detour;
    }

    private Distance total(const Distance first, const Distance second)
    {
        return Distance(first.metres + second.metres);
    }

    private Distance remaining(Distance first, Distance second)
    {
        return Distance(first.metres - second.metres);
    }

    private bool same(Distance first, Distance second)
    {
        return first.metres == second.metres;
    }

    private bool shorter(Distance first, Distance second)
    {
        return first.metres < second.metres;
    }
}

// A copied value has every member that a class has, except for those that would change it.
unittest
{
    import std.exception : enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!Distance();
    vm.registerOperator!(Distance, total)("__add");
    vm.registerOperator!(Distance, remaining)("__sub");
    vm.registerOperator!(Distance, same)("__eq");
    vm.registerOperator!(Distance, shorter)("__lt");
    vm.exportType!Distance();
    vm.execute(q{
        local short, long = Distance.new(500), Distance.new(1500, false)
        assert(short.metres == 500 and short.exact and not long.exact)
        assert(long.kilometres == 1.5)
        assert(long:scaled(2).metres == 3000 and not long:scaled(2).exact)
        assert(short:plus(1).metres == 501 and short:plus(long).metres == 2000)
        assert((short + long).metres == 2000 and (long - short).metres == 1000)
        assert(short < long and short == Distance.new(500) and short ~= long)
        assert(Distance.walk(2).metres == 10000)
        assert(Distance.describe(1) == "number" and Distance.describe(short) == "distance")
        short:check()
        local ok, reason = pcall(function() Distance.new(-1):check() end)
        assert(not ok and reason.code == "distance")
        for _, change in {
            function() short.metres = 1 end,
            function() short.exact = false end,
            function() short.kilometres = 1 end,
            function() short.scaled = nil end,
            function() short:plus("far") end,
            function() short.scaled(3, 2) end,
        } do
            assert(not pcall(change))
        end
        assert(short.metres == 500)
    }, "members");
    enforce(vm.api.definitions.length && vm.api.json.length && vm.api.markdown.length);
}

// A copied value crosses in every place that holds one.
unittest
{
    import std.exception : enforce;

    alias Extent = SumType!(Distance, string);

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!(Distance, Interval)();
    vm.setGlobal("origin", Distance(3, false));
    vm.setGlobal("marks", [Distance(1), Distance(2)]);
    vm.setGlobal("named", ["near": Distance(4)]);
    vm.setGlobal("route", Route("a", Distance(5), [Distance(6)]));
    vm.registerFunction("twice", (Distance value) => Distance(value.metres * 2));
    vm.registerFunction("sum", (Distance[] items) {
        double metres = 0;
        foreach (Distance item; items)
            metres += item.metres;
        return Distance(metres);
    });
    vm.registerFunction("named_", (Distance[string] items) => items);
    vm.registerFunction("extend", (Route route) {
        route.legs ~= route.total;
        route.detour = Distance(route.legs.length);
        return route;
    });
    vm.registerFunction("swap", (Extent extent) => extent.match!(
            (Distance value) => Extent("text"), (string text) => Extent(Distance(text.length))));
    vm.registerFunction("unit", (SumType!(Distance,
            Interval) either) => either.match!((Distance _) => "metres", (Interval _) => "seconds"));
    vm.registerFunction("maybe", (Nullable!Distance value) => value);
    vm.registerFunction("several", () => Returns!(Distance, Interval)(Distance(8), Interval(9)));
    vm.registerFunction("visit", (Distance delegate(Distance,
            Distance[]) visit) => visit(Distance(1), [Distance(2)]));
    vm.registerFunction("any", (Value value) => value);
    vm.execute(q{
        assert(origin.metres == 3 and not origin.exact)
        assert(marks[2].metres == 2 and named.near.metres == 4)
        assert(route.total.metres == 5 and route.legs[1].metres == 6 and route.detour == nil)
        assert(twice(origin).metres == 6 and sum(marks).metres == 3 and sum({}).metres == 0)
        assert(named_({ far = origin }).far.metres == 3)
        local extended = extend(route)
        assert(extended.legs[2].metres == 5 and extended.detour.metres == 2)
        assert(swap(origin) == "text" and swap("four").metres == 4)
        assert(maybe(origin).metres == 3 and maybe(nil) == nil and maybe() == nil)
        local distance, interval = several()
        assert(distance.metres == 8 and interval.seconds == 9)
        assert(unit(distance) == "metres" and unit(interval) == "seconds")
        assert(visit(function(value, list) return value:plus(list[1]) end).metres == 3)
        assert(any(origin).metres == 3)
        for _, wrong in { interval, {}, "text", 1 } do
            assert(not pcall(twice, wrong) and not pcall(sum, { wrong }))
        end
    }, "places");

    Function echo = vm.execute!Function("return function(...) return ... end", "echo");
    scope (exit)
        echo.release();
    enforce(echo.call!Distance(Distance(7, false)) == Distance(7, false));
    auto both = echo.call!(Returns!(Distance, Interval))(Distance(1), Interval(2, true));
    enforce(both[0] == Distance(1) && both[1] == Interval(2, true));
    enforce(echo.asDelegate!(Distance delegate(Distance))()(Distance(3)) == Distance(3));
}

// `tryCopy` answers with the content only if the userdata has the type that is asked for.
unittest
{
    import std.exception : enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!(Distance, Interval, OwnerTest)();
    auto objects = vm.objectScope();
    auto sample = objects.adopt(new OwnerTest);
    Function echo = vm.execute!Function("return function(value) return value end", "echo");
    auto copied = vm.copyValue(Distance(12, false));
    OpaqueUserdata object = echo.call!OpaqueUserdata(sample);
    scope (exit)
    {
        echo.release();
        copied.release();
        object.release();
    }

    Distance distance;
    enforce(copied.tryCopy(distance) && distance == Distance(12, false));
    Interval interval = Interval(5, true);
    enforce(!copied.tryCopy(interval) && interval == Interval.init);
    enforce(!object.tryCopy(distance) && distance == Distance.init);
    Foreign foreign;
    enforce(!copied.tryCopy(foreign));
    enforce(lua_gettop(vm.state) == 0);
}

version (unittest)
{
    /// An object of the host that scripts find by its key.
    @ScriptClass(Ownership.scriptOwned) private final class Station : NominalObject
    {
        private VM home;
        private ulong key;
        private double level = 0;

        this(VM home, ulong key)
        {
            this.home = home;
            this.key = key;
        }

        VM bindingVM()
        {
            return home;
        }

        ulong bindingKey() const nothrow @nogc
        {
            return key;
        }

        string bindingType()
        {
            return "Station";
        }
    }

    private final class StationMembers
    {
        @Expose @property double level(Station station)
        {
            return station.level;
        }

        @Expose @property void level(Station station, double value)
        {
            station.level = value;
        }
    }

    private class Outage : Exception
    {
        this()
        {
            super("private");
        }
    }

    private string label(int number)
    {
        return "free";
    }
}

// Every template of a VM and of its handles compiles and works from the side of the host.
unittest
{
    import std.exception : enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!Season();
    vm.register!(Distance, OwnerTest, Station, Gadget)();
    vm.registerShape!Station("Station", "", null, new StationMembers);
    vm.exportType!Season();
    vm.exportType!Distance("Length");
    vm.registerException((Outage _) => new LuauException(Failure.runtime, "No power", "outage"));
    vm.registerFunction!label();
    vm.registerFunction!label("renamed");
    vm.registerFunction("pointer", function(int number) => number + 1);
    vm.registerFunction("fail", () { throw new Outage; });
    auto objects = vm.objectScope();
    auto sample = objects.adopt(new OwnerTest);
    auto station = new Station(vm, 7);
    vm.setGlobal("sample", sample);
    vm.setGlobal("station", station);
    vm.setGlobal("gadget", new Gadget);
    vm.setGlobal("season", Season.autumn);
    vm.setGlobal("settings", ["depth": [1, 2]]);
    vm.execute(q{
        assert(label(1) == "free" and renamed(1) == "free" and pointer(1) == 2)
        assert(Season.autumn == season and Length.new(2).metres == 2 and settings.depth[2] == 2)
        station.level = 3
        assert(station.level == 3 and sample ~= nil)
        local ok, reason = pcall(fail)
        assert(not ok and reason.code == "outage")
    }, "registered");

    // Reading a property that is no query is refused inside a decision.
    vm.deciding = true;
    vm.execute(q{
        for _, read in { function() return station.level end, function() return gadget.levels end } do
            local ok, reason = pcall(read)
            assert(not ok and reason.code == "permission")
        end
        assert(gadget.level == 90)
    }, "decision");
    vm.deciding = vm.decisionViolation = false;

    enforce(vm.execute!int("return 4", "one") == 4);
    enforce(vm.execute!(Returns!(int, string))("return 4, 'a'",
            "two") == Returns!(int, string)(4, "a"));
    auto lease = vm.lease(station);
    enforce(vm.registered!Station(7) is station && vm.registeredCount!Station == 1);
    enforce(vm.registeredValues!Station == [station]);

    auto scoped = vm.referenceScope();
    Table table = scoped.keep(vm.newTable());
    Function echo = scoped.keep(vm.bind((Value value) => value));
    Function pointer = scoped.keep(vm.bind(function(double number) => -number));
    enforce(pointer.call!double(2) == -2 && echo.asDelegate!(string delegate(string))()("a") == "a");
    OpaqueUserdata held = scoped.keep(vm.copyValue(station));
    enforce(held.object!Station is station);

    table.set("place", station);
    table.set("far", Distance(9));
    enforce(table.contains("far") && table.get!Distance("far") == Distance(9));
    enforce(table.get!Station("place") is station);
    table.remove("place");
    enforce(!table.contains("place"));
    enforce(table.snapshot!(string, Distance) == ["far": Distance(9)]);
    auto entries = table.snapshot();
    enforce(entries.length == 1);
    foreach (ref TableEntry entry; entries)
        entry.release();

    vm.invalidate(sample);
    vm.execute("assert(not pcall(function() return sample.value end))", "revoked");
    foreach (Station live; vm.registeredValues!Station)
        vm.invalidate(live);
    enforce(vm.registeredCount!Station == 0);
    lease.release();
    scoped.close();
}

// A manual binding reads, keeps and appends values of any type through its context.
unittest
{
    import std.exception : collectException, enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!(Distance, Season)();
    Table kept, expired;
    auto contract = Declaration.function_("mix", ApiType(TypeKind.pack, null,
            [
                apiType!Distance, apiType!Season, apiType!(Distance[]),
                apiType!Value
    ]), Parameter("distance", apiType!Distance), Parameter("season",
            apiType!Season), Parameter("list", ApiType(TypeKind.primitive, "any")));
    vm.registerFunction(contract, (CallContext call) {
        Distance distance = call.argument(0).read!Distance;
        expired = call.argument(2).read!Table;
        kept = call.argument(2).retain!Table;
        call.append(Distance(distance.metres + 1));
        call.append(call.argument(1).read!Season);
        call.append(call.argument(2).read!(Distance[]));
        call.append(transfer(call.argument(0).retain!Value));
    });
    vm.exportType!Distance();
    vm.execute(q{
        local far, season, list, same = mix(Distance.new(2), "autumn", { Distance.new(4) })
        assert(far.metres == 3 and season == "autumn" and list[1].metres == 4 and same.metres == 2)
    }, "mix");
    enforce(kept.get!Distance(1) == Distance(4));
    enforce(collectException!LuauException(expired.contains(1)));
    kept.release();
}
