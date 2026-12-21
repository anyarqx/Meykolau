module meykolau.runtime;

import meykolau.compiler;
import meykolau.vm;
import meykolau.async;
import meykolau.modules;
import meykolau.project;
import meykolau.schema;
import std.traits : Parameters, ParameterIdentifierTuple, ParameterDefaults;
import std.math : isFinite;
import std.typecons : Nullable;
import std.algorithm : min;
import core.time : Duration, MonoTime, msecs;
import std.container.binaryheap : BinaryHeap, heapify;

enum TaskStatus
{
    ready,
    running,
    waiting,
    completed,
    failed,
    cancelled
}

struct StepBudget
{
    uint resumes;
    Duration elapsed = 1000.msecs;
}

struct StepResult
{
    uint resumed;
    size_t pending, ready;
    Nullable!double nextWake;
    bool budgetExhausted, pendingExternal;
}

struct RuntimeOptions
{
    VMOptions vm;
    ModuleLimits modules;
    WakeSignal wake;
    bool releaseCompileProfile;
    void delegate(Diagnostic) errorSink;
    uint maxContexts = 1024;
    uint maxConnections = 2048;
    uint maxPending = 256;
    size_t completionBytes = 1 << 20;
    uint maxTasks = 1024;
    uint maxTimers = 1024;
    uint maxQueuedEvents = 1024;
}

/// Early close and owner retirement use the same exactly-once disposal path.
final class OwnedResource
{
    private Runtime runtime;
    private void delegate() dispose;
    private Context context;
    private Task task;

    private this(T)(T owner, void delegate() release)
    {
        auto rt = owner.runtime;
        rt.requireMutation();
        ensure(release && owner.resources.length < rt.maxConnections,
                "OwnedResource limit", Failure.limit);
        runtime = rt;
        dispose = release;
        static if (is(T == Task))
            task = owner;
        else
            context = owner;
        owner.resources[this] = true;
    }

    void close()
    {
        if (!runtime)
            return;
        runtime.requireMutation();
        auto rt = runtime;
        auto release = dispose;
        if (task)
            task.resources.remove(this);
        else
            context.resources.remove(this);
        task = null;
        context = null;
        runtime = null;
        dispose = null;
        rt.cleanupNative(release);
    }
}

final class Context
{
    private Runtime runtime;
    private Context parent;
    private bool[Context] children;
    private bool[int] ownedTasks, ownedSubscriptions;
    private ReferenceScope values;
    private ObjectScope instances;
    private bool[OwnedResource] resources;
    private void delegate()[Object] sources;
    private bool closed, retiring;
    /// Schedule idempotent disposal at the next idle scheduler boundary.
    void requestClose()
    {
        runtime.checkThread();
        if (!closed)
        {
            retiring = true;
            runtime.cleanup[this] = &dispose;
        }
    }
    /// Revoke this owner now and release its resources at the nearest safe point.
    void retire()
    {
        runtime.checkThread();
        if (closed)
            return;
        if (runtime.machine.idle && !runtime.stepping)
            close();
        else
            requestClose();
    }

    private int id;
    private this(Runtime runtime, Context parent)
    {
        ensure(runtime.contexts.length < runtime.maxContexts
                && runtime.nextContext < int.max, "Context limit", Failure.limit);
        this.runtime = runtime;
        this.parent = parent;
        id = ++runtime.nextContext;
        runtime.contexts[this] = true;
        if (parent)
            parent.children[this] = true;
    }

    @property ReferenceScope references()
    {
        runtime.vm.ownerCheck();
        ensure(alive, "Context closed");
        if (!values)
        {
            values = runtime.vm.referenceScope();
        }
        return values;
    }

    @property ObjectScope objects()
    {
        runtime.requireMutation();
        ensure(alive, "Context closed");
        if (!instances)
            instances = runtime.vm.objectScope();
        return instances;
    }

    OwnedResource own(void delegate() release)
    {
        runtime.checkThread();
        ensure(alive, "Context closed");
        return new OwnedResource(this, release);
    }

    Context child()
    {
        runtime.requireMutation();
        runtime.vm.ownerCheck();
        ensure(alive, "Context closed");
        return new Context(runtime, this);
    }

    private bool alive()
    {
        for (auto ctx = this; ctx !is null; ctx = ctx.parent)
            if (ctx.closed || ctx.retiring)
                return false;
        return true;
    }

    void close()
    {
        runtime.checkThread();
        if (closed)
            return;
        runtime.vm.requireIdle();
        ensure(!runtime.stepping, "Context close during step");
        scope (failure)
            runtime.close();
        dispose();
    }

    private void dispose()
    {
        if (closed)
            return;
        // Revoke the subtree first. Physical teardown visits only indexed owners.
        closed = true;
        Context[] batch = [this];
        for (size_t i; i < batch.length; ++i)
            foreach (child; batch[i].children.byKey)
            {
                child.closed = true;
                batch ~= child;
            }
        foreach_reverse (ctx; batch)
        {
            foreach (id; ctx.ownedTasks.keys)
                if (auto task = id in runtime.tasks)
                    runtime.finish(*task, TaskStatus.cancelled);
            foreach (resource; ctx.resources.keys)
                resource.close();
            ctx.resources = null;
            if (ctx.instances)
                ctx.instances.close();
            ctx.instances = null;
            foreach (closeSource; ctx.sources.values)
                closeSource();
            foreach (id; ctx.ownedSubscriptions.keys)
                if (auto sub = id in runtime.subscriptions)
                {
                    scope (exit)
                        runtime.unsubscribe(id);
                    if (!runtime.closed)
                        sub.detach.call();
                }
            if (ctx.values)
                ctx.values.close();
            ctx.values = null;
            ctx.children = null;
            ctx.sources = null;
            runtime.cleanup.remove(ctx);
            runtime.contexts.remove(ctx);
        }
        if (parent)
            parent.children.remove(this);
        runtime.maintain();
    }
}

final class Task
{
    private Runtime runtime;
    private import core.thread : Thread;

    private Thread thread;

    private void checkThread()
    {
        ensure(thread is Thread.getThis(), "Wrong task thread");
    }

    private Context context;
    private int id;
    private Function driver;
    private Table cell;
    private TaskStatus state;
    private Pending operation;
    private int waitId, subscription;
    private Task prevListener, nextListener;
    private Task joining;
    private Task[] joiners;
    private string outcome;
    private Table waitList;
    private Table payload;
    private string waitError;
    private bool timed, eventQueued, queued;
    private double since, deadline;
    private ulong sequence;
    private bool[OwnedResource] resources;
    private void delegate(TaskStatus) nothrow terminal;

    OwnedResource own(void delegate() release)
    {
        checkThread();
        ensure(runtime && runtime.current is this && context.alive
                && !cancelRequested, "Inactive task owner");
        return new OwnedResource(this, release);
    }

    /// A single owner-thread bookkeeping notification. No VM calls or scheduling.
    void onFinish(void delegate(TaskStatus) nothrow mark)
    {
        checkThread();
        ensure(runtime && mark && !terminal, "Inactive or observed task");
        runtime.requireMutation();
        terminal = mark;
    }

    private bool retireOwnerOnFailure;
    /// A failed entry can retire the explicit owner of its child tasks and subscriptions.
    void closeOwnerOnFailure()
    {
        checkThread();
        retireOwnerOnFailure = true;
    }

    private Cancellation token;
    private bool cancelRequested()
    {
        return token.requested;
    }

    @property Cancellation cancellation()
    {
        checkThread();
        return token;
    }

    private string source, message;
    private Diagnostic detail;
    private this()
    {
    }

    @property TaskStatus status()
    {
        checkThread();
        return state;
    }

    @property Diagnostic details()
    {
        checkThread();
        return detail;
    }

    @property string diagnostic()
    {
        checkThread();
        return message;
    }

    void cancel()
    {
        checkThread();
        if (runtime)
            runtime.cancel(id);
    }
}

private void ensure(bool ok, string reason, Failure kind = Failure.runtime)
{
    if (!ok)
        throw new LuauException(kind, reason);
}

private void rejectCompletion(string message)
{
    throw new LuauException(Failure.asyncOperation, message);
}

private struct Timer
{
    double deadline;
    ulong sequence;
    Task task;
    bool live()
    {
        return task.timed && task.sequence == sequence;
    }
}

private bool later(Timer a, Timer b)
{
    return a.deadline > b.deadline || (a.deadline == b.deadline && a.sequence > b.sequence);
}

struct RuntimeStats
{
    VMStats vm;
    size_t tasks, ready, timers, connections, waiters, pendingOperations, modules;
    size_t completed, failed, cancelled;
    size_t queuedBytes, peakQueuedBytes, queuedEvents;
    size_t contexts, waitingTasks, loadedModules, failedModules, cleanupFailures;
}

final class Runtime
{
    private VM machine;
    private size_t failedCleanup;

    /// Available even after close. Host exception text is never passed to scripts.
    size_t cleanupFailures()
    {
        checkThread();
        return failedCleanup;
    }

    private void cleanupNative(void delegate() release)
    {
        machine.cleaning = true;
        scope (exit)
            machine.cleaning = false;
        try
        {
            release();
        }
        catch (Exception)
        {
            if (failedCleanup < size_t.max)
                ++failedCleanup;
        }
    }

    uint taskLimit()
    {
        checkThread();
        return maxTasks;
    }

    bool canSchedule(size_t count, bool newContext = false)
    {
        checkThread();
        return !closed && count <= maxTasks - tasks.length && (!newContext
                || contexts.length < maxContexts);
    }

    private Modules modules;
    private string delegate(OpaqueUserdata) moduleRequest;

    /// Resolve an application handle to a catalog request. Called before every
    /// cache lookup, so a retired handle cannot retain import authority.
    void resolveModuleHandles(string delegate(OpaqueUserdata) resolve)
    {
        machine.ownerCheck();
        ensure(machine.phase == Phase.configuring && !moduleRequest && resolve,
                "Invalid module resolver", Failure.configuration);
        moduleRequest = resolve;
    }

    private Value importModule(Value input)
    {
        import std.sumtype : match;
        import std.utf : validate;

        string request;
        input.match!((v) {
            static if (is(typeof(v) == ByteString))
            {
                auto text = cast(string) v.bytes;
                validate(text);
                request = text;
            }
            else static if (is(typeof(v) == OpaqueUserdata))
            {
                ensure(moduleRequest !is null, "Unsupported module handle");
                request = moduleRequest(v);
            }
            else
                throw new LuauException(Failure.argument, "Expected module request");
        });
        return modules.lookup(request);
    }

    private bool releaseCompileProfile;
    private Context root;
    private uint maxContexts;
    private int nextContext;
    private bool[Context] contexts;
    // Keys are already-admitted owners. Only private retirement routines enter
    // this queue and no closure calls user code.
    private void delegate()[Object] cleanup;

    private void flushCleanup()
    {
        if (!cleanup.length)
            return;
        auto batch = cleanup;
        cleanup = null;
        foreach (dispose; batch)
            dispose();
    }

    private Function makeDriver, wrapAsync;
    private Table managedThreads;
    private struct Subscription
    {
        Context owner;
        Function detach;
        Connection connection;
        Task first;
    }

    private Subscription[int] subscriptions;
    private Task[int] waiters;
    private int nextWait;
    private int nextConnection;
    private uint maxConnections;
    private Function makeSignal;
    private struct Dispatch
    {
        size_t limit;
        Task[] listeners;
    }
    private Dispatch* dispatch;
    private Function connectSource, emitSource, closeSource;
    private Mailbox channel;
    private uint maxPending, pending;
    private Task[int] tasks;

    private size_t completed, failed, cancelled;
    private void delegate(Diagnostic) errorSink;
    private Task[] ready, deferred, checking;
    private size_t checkIndex;
    private size_t head, liveReady;
    private BinaryHeap!(Timer[], later) timers;
    private Task current;
    private Cancellation notices;
    private uint maxTasks, maxTimers, maxQueuedEvents;
    private uint liveTimers, queuedEvents;
    private bool stepping, closed;
    private int nextId;
    private ulong sequence;
    private double now = 0;
    private bool sampled;

    this(RuntimeOptions options = RuntimeOptions.init)
    {
        machine = new VM(options.vm);
        errorSink = options.errorSink;
        notices = new Cancellation;
        notices.wake = machine.cancellation.wake = options.wake;
        scope (failure)
            machine.shutdown();
        releaseCompileProfile = options.releaseCompileProfile;
        modules = new Modules(machine, options.modules, releaseCompileProfile);
        auto requireFn = machine.bind(&importModule, true);
        scope (exit)
            requireFn.release();
        machine.install("require", requireFn);
        channel = new Mailbox(options.completionBytes, options.wake);
        maxPending = options.maxPending;
        maxTasks = options.maxTasks;
        maxTimers = options.maxTimers;
        maxQueuedEvents = options.maxQueuedEvents;
        timers = heapify!later(cast(Timer[]) null);
        maxContexts = options.maxContexts;
        root = new Context(this, null);
        auto setup = machine.loadChunk(compile(import("task.luau"), "@std/task"));
        scope (exit)
            setup.release();
        auto factory = setup.call!Function();
        scope (exit)
            factory.release();
        auto admitFn = machine.bind(&admit);
        auto armFn = machine.bind(&arm);
        auto cancelFn = machine.bind(&cancel);
        scope (exit)
        {
            admitFn.release();
            armFn.release();
            cancelFn.release();
        }
        auto reportError = machine.taskErrorHandler();
        scope (exit)
            reportError.release();
        managedThreads = machine.newTable(true);
        auto joinFn = machine.bind(&joinTask);
        scope (exit)
            joinFn.release();
        auto checkpointFn = machine.bind(&checkpoint);
        scope (exit)
            checkpointFn.release();
        auto pair = factory.call!(Returns!(Table, Function, Function, Function))(admitFn,
                armFn, cancelFn, reportError, managedThreads, checkpointFn, joinFn);
        scope (exit)
            pair[0].release();
        machine.install("task", pair[0]);
        makeDriver = pair[1];
        wrapAsync = pair[2];
        scope (exit)
            pair[3].release();
        maxConnections = options.maxConnections;
        auto signalChunk = machine.loadChunk(compile(import("signal.luau"), "@std/signal-factory"));
        scope (exit)
            signalChunk.release();
        auto initialize = signalChunk.call!Function();
        scope (exit)
            initialize.release();
        auto on = machine.bind(&subscribe);
        auto off = machine.bind(&unsubscribe);
        auto events = machine.bind(&admitEvents);
        scope (exit)
        {
            on.release();
            off.release();
            events.release();
        }
        auto waitFn = machine.bind(&armSignal);
        scope (exit)
            waitFn.release();
        auto closeWaitFn = machine.bind(&closeWait);
        scope (exit)
            closeWaitFn.release();
        auto guard = machine.bind(&requireMutation);
        scope (exit)
            guard.release();
        auto api = initialize.call!(Returns!(Table, Function, Function,
                Function, Function))(makeDriver, on, off, events, pair[3],
                waitFn, closeWaitFn, guard);
        auto signals = api[0];
        scope (exit)
            signals.release();
        makeSignal = api[4];
        connectSource = api[1];
        emitSource = api[2];
        closeSource = api[3];
        machine.registry.includeRuntime();
        modules.addValue("@std/signal", signals,
                analysisHeader ~ "return (nil :: unknown) :: SignalLibrary\n");
        machine.claim();
    }

    private void checkThread()
    {
        auto phase = machine.phase;
        ensure(!machine.cleaning, "Scheduler unavailable during cleanup");
    }

    @property VM vm()
    {
        checkThread();
        return machine;
    }

    /// Host maintenance that examines weak values must start between steps and calls.
    void collect()
    {
        machine.requireIdle();
        ensure(!stepping, "Collection requested during step");
        machine.collect();
    }

    @property RuntimeStats stats()
    {
        machine.ownerCheck();
        auto bytes = channel.usage();
        size_t waiting;
        foreach (task; tasks)
            if (task.state == TaskStatus.waiting)
                ++waiting;
        auto cache = modules.cacheCounts;
        return RuntimeStats(machine.stats, tasks.length, liveReady, liveTimers, subscriptions.length,
                waiters.length, pending, modules.count, completed, failed, cancelled,
                bytes[0], bytes[1], queuedEvents, contexts.length, waiting,
                cache[0], cache[1], failedCleanup);
    }

    bool hasImmediateWork()
    {
        machine.ownerCheck();
        return liveReady || cleanup.length || checking.length || (tasks.length
                && notices.requested) || (tasks.length
                && machine.cancellation.requested) || (pending && channel.ready);
    }

    void requireMutation()
    {
        checkThread();
        machine.effect();
    }

    /// Scope administrative admission to a synchronous host check. An attempted
    /// forbidden effect rejects the check even if a script catches the error.
    void readOnly(scope void delegate() action)
    {
        requireMutation();
        machine.deciding = true;
        scope (exit)
        {
            machine.deciding = false;
            machine.decisionViolation = false;
        }
        action();
        ensure(!machine.decisionViolation, "Rejected decision side effect", Failure.permission);
    }

    bool decide(Args...)(Function predicate, Args args)
    {
        requireMutation();
        machine.predicate = true;
        scope (exit)
            machine.predicate = false;
        bool approved;
        readOnly({ approved = predicate.call!bool(args); });
        return approved;
    }

    Task executingTask()
    {
        machine.ownerCheck();
        return current;
    }

    Context executionOwner()
    {
        machine.ownerCheck();
        return current ? current.context : null;
    }

    @property Context context()
    {
        checkThread();
        return root;
    }

    private int subscribe(Function detach)
    {
        requireMutation();
        ensure(subscriptions.length < maxConnections && nextConnection < int.max,
                "Connection limit", Failure.limit);
        ensure(!modules.initializing, "Subscriptions unavailable during module initialization");
        auto owner = current ? current.context : root;
        ensure(owner.alive, "Closed subscription owner");
        auto id = ++nextConnection;
        subscriptions[id] = Subscription(owner, detach.retain());
        owner.ownedSubscriptions[id] = true;
        return id;
    }

    private void unsubscribe(int id)
    {
        requireMutation();
        if (auto sub = id in subscriptions)
        {
            while (sub.first)
                finish(sub.first, TaskStatus.cancelled);
            if (sub.connection)
            {
                cleanup.remove(sub.connection);
                sub.connection.runtime = null;
            }
            sub.owner.ownedSubscriptions.remove(id);
            sub.detach.release();
            subscriptions.remove(id);
        }
    }

    private int armSignal(Table list, Nullable!double timeout)
    {
        requireMutation();
        ensure(!modules.initializing && current !is null && current.state == TaskStatus.running
                && !current.cancelRequested && nextWait < int.max, "Invalid signal wait");
        auto retained = list.retain();
        scope (failure)
            retained.release();
        if (!timeout.isNull)
        {
            current.deadline = wakeTime(timeout.get);
            reserveTimer(current);
        }
        scope (failure)
            releaseTimer(current);
        current.sequence = nextSequence();
        setStatus(current, TaskStatus.waiting);
        current.waitList = retained;
        current.waitId = ++nextWait;
        waiters[current.waitId] = current;
        return current.waitId;
    }

    private void detach(Task task, bool notify = true)
    {
        if (!task.waitId)
            return;
        auto id = task.waitId;
        task.waitId = 0;
        waiters.remove(id);
        scope (exit)
        {
            task.waitList.release();
            task.waitList = Table.init;
        }
        if (notify && !closed)
            task.waitList.remove(id); // private table, raw deletion
    }

    private void closeWait(int id)
    {
        if (auto slot = id in waiters)
        {
            auto task = *slot;
            detach(task, false);
            releaseTimer(task);
            task.waitError = "Signal closed";
            queue(task);
            maintain();
        }
    }

    private void admitEvents(Function[] jobs, int[] ids, int[] pendingIds, Table payload)
    {
        requireMutation();
        ensure(!modules.initializing && jobs.length == ids.length, "Invalid signal admission");
        if (dispatch && jobs.length > dispatch.limit)
            throw new LuauException(Failure.limit, "Listener batch limit");
        if (jobs.length > maxTasks - tasks.length)
            throw new LuauException(Failure.limit, "Signal queue limit");
        if (jobs.length > maxQueuedEvents - queuedEvents
                || pendingIds.length > maxQueuedEvents - queuedEvents - jobs.length)
            throw new LuauException(Failure.limit, "Queued event limit");
        Task[] batch, waiting;
        Table[] retained;
        batch.reserve(jobs.length);
        ready.reserve(ready.length + jobs.length + pendingIds.length);
        scope (failure)
        {
            foreach (task; batch)
                finish(task, TaskStatus.cancelled);
            foreach (ref refValue; retained)
                refValue.release();
            compact();
        }
        foreach (id; pendingIds)
            if (auto waiter = id in waiters)
            {
                waiting ~= *waiter;
                retained ~= payload.retain();
            }
        foreach (i, driver; jobs)
        {
            auto sub = ids[i] in subscriptions;
            ensure(sub !is null && sub.owner.alive, "Closed subscription");
            auto task = enqueue(driver, Table.init, sub.owner, 0, 0);
            task.subscription = ids[i];
            task.nextListener = sub.first;
            if (sub.first)
                sub.first.prevListener = task;
            sub.first = task;
            task.eventQueued = true;
            ++queuedEvents;
            batch ~= task;
        }
        foreach (i, t; waiting)
        {
            detach(t, false);
            releaseTimer(t);
            t.eventQueued = true;
            ++queuedEvents;
            t.payload = retained[i];
            retained[i] = Table.init;
            queue(t);
        }
        if (dispatch)
            dispatch.listeners = batch;
        if (waiting.length)
            maintain();
    }

    Signal!Args newSignal(Args...)(Context owner = null, bool collectibleObserver = false)
    {
        requireMutation();
        machine.ownerCheck();
        if (!owner)
            owner = root;
        ensure(owner.runtime is this && owner.alive, "Invalid signal owner");
        auto source = new Signal!Args(owner,
                makeSignal.call!Table(collectibleObserver), collectibleObserver);
        owner.sources[source] = &source.dispose;
        return source;
    }

    string[string] analysisFiles(string identity = "@host")
    {
        machine.ownerCheck();
        return modules.analysisFiles(identity);
    }

    void addProject(Project project)
    {
        machine.ownerCheck();
        project.each((id, source) { addModule(id, source); });
    }

    void registerModule(string id, ManualBinding[] bindings)
    {
        import std.algorithm : startsWith;

        machine.ownerCheck();
        ensure(machine.phase == Phase.configuring && id.startsWith("@native/"),
                "Invalid native module");
        scope (failure)
            close();
        Declaration[] members;
        auto table = machine.manualTable(bindings, members);
        scope (exit)
            table.release();
        machine.registry.addModule(id, members);
        modules.addValue(id, table);
    }

    void registerModule(alias api)(string id)
    {
        import std.traits : hasUDA, isSomeFunction;
        import std.algorithm : startsWith;

        ensure(machine.phase == Phase.configuring && id.startsWith("@native/"),
                "Invalid native module");
        scope (failure)
            close();
        auto exports = machine.newTable();
        scope (exit)
            exports.release();
        ModuleBinder binder = {machine, exports};
        machine.registry.buildModule!(api, ModuleBinder)(id, &binder);
        exports.freeze();
        modules.addValue(id, exports);
    }

    void addModule(string id, string source)
    {
        modules.add(id, source);
    }

    void addModule(Chunk artifact)
    {
        modules.add(artifact);
    }

    void addAlias(string name, string root)
    {
        modules.addAlias(name, root);
    }

    /// fn receives a Completion!T followed by ordinary by-copy arguments.
    void registerAsync(alias fn)(string name)
    {
        machine.ownerCheck();
        ensure(machine.phase == Phase.configuring, "Async configuration sealed",
                Failure.configuration);
        alias Args = Parameters!fn;
        static assert(Args.length > 0 && is(Args[0] == Completion!R, R),
                "Async binding requires a Completion as first argument");
        static if (is(Args[0] == Completion!Result, Result))
            alias R = Result;
        alias Input = Args[1 .. $];
        static foreach (T; Input)
            static assert(is(T == string) || __traits(isArithmetic, T),
                    "Async input must be copied immutable data");
        void startOperation(Input input)
        {
            requireMutation();
            ensure(!modules.initializing && current !is null && current.state == TaskStatus.running
                    && !current.cancelRequested, "Async admission requires a running task");
            ensure(pending < maxPending, "Pending operation limit", Failure.limit);
            auto token = new Completion!R(channel, current.id);
            setStatus(current, TaskStatus.waiting);
            current.operation = new Delivery!R(token);
            pending++;
            scope (failure)
            {
                current.operation.discard();
                current.operation = null;
                pending--;
                setStatus(current, TaskStatus.running);
            }
            fn(token, input);
        }

        if (!machine.permits(requiredCapability!fn))
            return;
        auto begin = machine.bind(&startOperation);
        scope (exit)
            begin.release();
        auto reject = machine.binding!rejectCompletion();
        scope (exit)
            reject.release();
        auto wrapped = wrapAsync.call!Function(begin, reject);
        scope (exit)
            wrapped.release();
        machine.install(name, wrapped);
        scope (failure)
            close();
        machine.registry.registerAsync!fn(name);
    }

    Task start(string source, string name, Context owner = null)
    {
        machine.ownerCheck();
        machine.requireIdle();
        ensure(!stepping, "Cannot start during a step");
        if (!owner)
            owner = root;
        ensure(owner.runtime is this && owner.alive, "Invalid task owner");
        auto fn = machine.load(compile(source, name,
                CompileOptions(releaseCompileProfile, machine.sourceByteLimit)));
        scope (exit)
            fn.release();
        auto driver = makeDriver.call!Function(fn);
        scope (exit)
            driver.release();
        auto entry = enqueue(driver, Table.init, owner, 0, 0);
        entry.source = name;
        return entry;
    }

    /// Queue an existing function under an explicit owner without running it on the calling stack.
    Task schedule(Args...)(Context owner, Function fn, Args args)
    {
        requireMutation();
        machine.ownerCheck();
        ensure(owner && owner.runtime is this && owner.alive && !modules.initializing
                && (!current || (current.context.alive && !current.cancelRequested)),
                "Invalid scheduling owner");
        machine.seal();
        auto driver = makeDriver.call!Function(fn, args);
        scope (exit)
            driver.release();
        return enqueue(driver, Table.init, owner, 0, 0);
    }

    private Task enqueue(Function driver, Table cell, Context owner, int mode, double delay)
    {
        ensure(tasks.length < maxTasks && nextId < int.max, "Task limit", Failure.limit);
        auto deadline = wakeTime(delay);
        auto task = new Task;
        task.id = ++nextId;
        task.runtime = this;
        task.thread = task.Thread.getThis();
        if (current)
            task.source = current.source;
        task.token = new Cancellation(notices);
        task.context = owner;
        task.driver = driver.retain();
        scope (failure)
            task.driver.release();
        if (cell != Table.init)
            task.cell = cell.retain();
        scope (failure)
            task.cell.release();
        task.deadline = deadline;
        task.sequence = nextSequence();
        if (mode == 2)
            reserveTimer(task);
        scope (failure)
            releaseTimer(task);
        tasks[task.id] = task;
        owner.ownedTasks[task.id] = true;
        scope (failure)
        {
            owner.ownedTasks.remove(task.id);
            tasks.remove(task.id);
        }
        final switch (mode)
        {
        case 0:
            queue(task);
            break;
        case 1:
            queue(task, true);
            break;
        case 2:
            timers.insert(Timer(task.deadline, task.sequence, task));
            break;
        }
        return task;
    }

    private int admit(Function driver, Table cell, int mode, double delay)
    {
        requireMutation();
        ensure(!modules.initializing && current !is null && current.context.alive
                && !current.cancelRequested, "Task admission requires a running task");
        return enqueue(driver, cell, current.context, mode, delay).id;
    }

    private double wakeTime(double delay)
    {
        ensure(isFinite(delay) && delay >= 0 && isFinite(now + delay),
                "Invalid duration", Failure.argument);
        return now + delay;
    }

    private ulong nextSequence()
    {
        ensure(sequence < ulong.max, "Timer sequence exhausted", Failure.limit);
        return ++sequence;
    }

    private void reserveTimer(Task task)
    {
        if (liveTimers >= maxTimers)
            throw new LuauException(Failure.limit, "Timer limit");
        task.timed = true;
        ++liveTimers;
    }

    private void releaseTimer(Task task)
    {
        if (task.timed)
        {
            task.timed = false;
            --liveTimers;
        }
    }

    private void releaseEvent(Task task)
    {
        if (task.subscription)
        {
            if (task.prevListener)
                task.prevListener.nextListener = task.nextListener;
            else
                subscriptions[task.subscription].first = task.nextListener;
            if (task.nextListener)
                task.nextListener.prevListener = task.prevListener;
            task.prevListener = task.nextListener = null;
            task.subscription = 0;
        }
        if (task.eventQueued)
        {
            task.eventQueued = false;
            --queuedEvents;
        }
    }

    private void joinTask(int id)
    {
        requireMutation();
        ensure(!modules.initializing && current && current.context.alive && !current.cancelRequested
                && current.state == TaskStatus.running, "Join requires a running task");
        auto entry = id in tasks;
        ensure(entry !is null, "Invalid task handle");
        for (auto ancestor = *entry; ancestor; ancestor = ancestor.joining)
            ensure(ancestor !is current, "Cyclic task join");
        setStatus(current, TaskStatus.waiting);
        current.joining = *entry;
        (*entry).joiners ~= current;
    }

    private void checkpoint()
    {
        requireMutation();
        ensure(!modules.initializing && current && current.state == TaskStatus.running
                && !current.cancelRequested && current.context.alive, "Invalid checkpoint");
        current.since = now;
        setStatus(current, TaskStatus.waiting);
        queue(current, true);
    }

    private void arm(double delay)
    {
        requireMutation();
        ensure(!modules.initializing && current !is null
                && current.state == TaskStatus.running && !current.cancelRequested, "Invalid wait");
        current.deadline = wakeTime(delay);
        current.sequence = nextSequence();
        current.since = now;
        reserveTimer(current);
        scope (failure)
            releaseTimer(current);
        setStatus(current, TaskStatus.waiting);
    }

    private void setStatus(Task task, TaskStatus state)
    {
        import std.conv : to;

        if (task.cell != Table.init)
            task.cell.set("status", state.to!string);
        task.state = state;
    }

    private void finish(Task task, TaskStatus status)
    {
        if (status == TaskStatus.cancelled)
        {
            task.message = machine.cancellation.requested
                ? "VM execution cancelled" : "Task cancelled";
            task.detail = Diagnostic(Failure.cancelled, task.message,
                    task.source, task.detail.trace, task.id, task.context.id);
        }
        scope (exit)
        {
            task.token.detach();
            task.state = status;
            foreach (resource; task.resources.keys)
                resource.close();
            task.resources = null;
            unqueue(task);
            releaseTimer(task);
            releaseEvent(task);
            task.payload.release();
            if (task.operation)
            {
                task.operation.discard();
                task.operation = null;
                pending--;
            }
            task.context.ownedTasks.remove(task.id);
            tasks.remove(task.id);
            if (task.joining)
            {
                import std.algorithm : remove;

                task.joining.joiners = task.joining.joiners.remove!(j => j is task);
                task.joining = null;
            }
            import std.conv : to;

            foreach (waiter; task.joiners)
            {
                waiter.joining = null;
                if (!closed && waiter.context.alive)
                {
                    waiter.outcome = status.to!string;
                    queue(waiter, true);
                }
            }
            task.joiners = null;
            task.driver.release();
            task.driver = Function.init;
            task.cell.release();
            task.cell = Table.init;
            if (status == TaskStatus.failed && task.retireOwnerOnFailure)
                task.context.requestClose();
            task.context = null;
            task.runtime = null;
            if (status == TaskStatus.failed)
                failed++;
            else if (status == TaskStatus.cancelled)
                cancelled++;
            else
                completed++;
            if (task.terminal)
            {
                machine.cleaning = true;
                scope (exit)
                    machine.cleaning = false;
                task.terminal(status);
                task.terminal = null;
            }
        }
        machine.retireThread(managedThreads, task.driver);
        detach(task);
        if (!closed)
            setStatus(task, status);
    }

    private void cancel(int id)
    {
        requireMutation();
        checkThread();
        if (auto entry = id in tasks)
        {
            auto task = *entry;
            task.token.request();
            if (task !is current)
            {
                finish(task, TaskStatus.cancelled);
                maintain();
            }
        }
    }

    private void queue(Task task, bool delayed = false)
    {
        ensure(!task.queued, "Duplicate task admission");
        if (delayed)
            deferred ~= task;
        else
            ready ~= task;
        task.queued = true;
        ++liveReady;
    }

    private void unqueue(Task task)
    {
        if (task.queued)
        {
            task.queued = false;
            --liveReady;
        }
    }

    private void maintain()
    {
        if (ready.length + timers.length + deferred.length > 64 + 2 * tasks.length)
            compact();
    }

    private void compact()
    {
        import std.algorithm : filter;
        import std.array : array;

        bool live(Task task)
        {
            return (task.id in tasks) !is null;
        }

        ready = ready[head .. $].filter!live.array;
        head = 0;
        deferred = deferred.filter!live.array;
        auto kept = timers.release().filter!(e => e.live).array;
        timers = heapify!later(kept);
    }

    StepResult step(double time, uint resumes)
    {
        return step(time, StepBudget(resumes));
    }

    StepResult step(double time, StepBudget budget)
    {
        auto start = MonoTime.currTime;
        ensure(budget.elapsed > Duration.zero && budget.elapsed <= int.max.msecs,
                "Invalid step duration", Failure.argument);
        auto end = start + budget.elapsed;
        machine.ownerCheck();
        machine.requireIdle();
        ensure(!stepping && isFinite(time) && (!sampled || time >= now), "Invalid scheduler step");
        try
        {
            flushCleanup();
        }
        catch (LuauException ex)
        {
            close();
            throw ex;
        }
        sampled = true;
        now = time;
        if (!tasks.length)
        {
            checking = ready = deferred = null;
            head = checkIndex = 0;
            if (!timers.empty)
                timers = heapify!later(cast(Timer[]) null);
            return StepResult.init;
        }
        stepping = true;
        // Exceptions escaping queue maintenance may interrupt an ownership transition.
        // Owner teardown discards the remaining work before the host observes failure.
        scope (failure)
            close();
        scope (exit)
        {
            stepping = false;
            current = null;
        }
        maintain();
        // Reserve time for each source of eligible work and the actual resumes.
        // An unfinished scan, mailbox or timer heap stays owned by the runtime.
        auto quarter = budget.elapsed / 4;
        auto scanEnd = start + quarter;
        auto deliveryEnd = scanEnd + quarter;
        auto promotionEnd = end - quarter;
        if (budget.resumes && !checking.length && (notices.takeNotice
                || machine.cancellation.requested))
        {
            checking = tasks.values;
            checkIndex = 0;
        }
        while (checkIndex < checking.length && budget.resumes && MonoTime.currTime < scanEnd)
        {
            auto task = checking[checkIndex++];
            if ((task.id in tasks) && (task.cancelRequested || machine.cancellation.requested))
            {
                finish(task, TaskStatus.cancelled);
                maintain();
            }
        }
        if (checkIndex == checking.length)
        {
            checking = null;
            checkIndex = 0;
        }
        while (budget.resumes && MonoTime.currTime < deliveryEnd)
        {
            int id = channel.pop();
            if (!id)
                break;
            if (auto task = id in tasks)
                queue(*task);
        }
        bool maintenancePending = checking.length != 0 || (channel.ready
                && MonoTime.currTime >= deliveryEnd);
        while (budget.resumes && !timers.empty && MonoTime.currTime < promotionEnd)
        {
            auto record = timers.front;
            if (record.live && record.deadline > now)
                break;
            timers.removeFront();
            if (!record.live)
                continue;
            auto timer = record.task;
            releaseTimer(timer);
            if (timer.waitId)
            {
                detach(timer);
                timer.waitError = "Signal wait timed out";
            }
            queue(timer);
        }
        maintenancePending |= !timers.empty && timers.front.deadline <= now;
        if (budget.resumes && MonoTime.currTime < end)
        {
            ready ~= deferred;
            deferred = null;
        }
        StepResult result;
        while (head < ready.length && result.resumed < budget.resumes && MonoTime.currTime < end)
        {
            current = ready[head];
            ready[head++] = null;
            if (head >= 64 && head >= ready.length / 2)
            {
                ready = ready[head .. $];
                head = 0;
            }
            if (current.id !in tasks)
            {
                current = null;
                continue;
            }
            if (!current.context.alive || current.cancelRequested || machine.cancellation.requested)
            {
                finish(current, TaskStatus.cancelled);
                current = null;
                continue;
            }
            unqueue(current);
            releaseEvent(current);
            result.resumed++;

            auto contextId = current.context.id;
            auto elapsed = current.state == TaskStatus.waiting ? now - current.since : 0;
            try
            {
                setStatus(current, TaskStatus.running);
                bool done;
                {
                    machine.taskCancellation(current.token);
                    scope (exit)
                    {
                        machine.taskCancellation(null);
                    }
                    if (auto op = current.operation)
                    {
                        current.operation = null;
                        pending--;
                        done = op.resume(current.driver);
                    }
                    else if (current.outcome.length)
                    {
                        auto outcome = current.outcome;
                        current.outcome = null;
                        done = current.driver.call!bool(outcome);
                    }
                    else if (current.waitError.length)
                    {
                        auto error = current.waitError;
                        current.waitError = null;
                        done = current.driver.call!bool(false, error);
                    }
                    else if (current.payload != Table.init)
                    {
                        auto data = current.payload;
                        current.payload = Table.init;
                        scope (exit)
                            data.release();
                        done = current.driver.call!bool(true, data);
                    }
                    else
                        done = current.driver.call!bool(elapsed);
                }
                if (current.cancelRequested)
                    finish(current, TaskStatus.cancelled);
                else if (done)
                    finish(current, TaskStatus.completed);
                else if (current.state == TaskStatus.waiting)
                {
                    if (current.timed)
                        timers.insert(Timer(current.deadline, current.sequence, current));
                }
                else
                    throw new LuauException(Failure.runtime, "Unrecognized task wait");
            }
            catch (LuauException ex)
            {
                current.message = ex.msg;
                auto detail = Diagnostic(ex.diagnostic.kind, ex.msg, ex.diagnostic.source.length
                        ? ex.diagnostic.source : current.source,
                        ex.diagnostic.trace, current.id, contextId);
                current.detail = detail;
                if (current.id in tasks)
                {
                    auto status = current.cancelRequested || machine.cancellation.requested
                        ? TaskStatus.cancelled : TaskStatus.failed;
                    finish(current, status);
                    if (status == TaskStatus.failed && errorSink)
                    {
                        try
                        {
                            errorSink(detail);
                        }
                        catch (Exception)
                        { /* A host observer cannot abort scheduler cleanup. */ }
                    }
                }
            }
            current = null;
            flushCleanup();
        }
        ready = head == ready.length ? null : ready[head .. $];
        head = 0;
        flushCleanup();
        result.ready = liveReady;
        result.pending = tasks.length;
        result.pendingExternal = pending != 0;
        while (!timers.empty && !timers.front.live)
            timers.removeFront();
        if (!timers.empty)
            result.nextWake = timers.front.deadline;
        result.budgetExhausted = maintenancePending || ((result.resumed == budget.resumes
                || MonoTime.currTime >= end) && (result.ready || notices.requested || machine.cancellation.requested
                || channel.ready || (!result.nextWake.isNull
                && result.nextWake.get <= now) || (result.resumed && MonoTime.currTime >= end)));
        return result;
    }

    void close()
    {
        checkThread();
        if (closed)
            return;
        machine.requireIdle();
        ensure(!stepping, "Cannot close during scheduler step");
        scope (exit)
        {
            machine.shutdown();
            closed = true;
        }
        closed = true;
        notices.detach();
        channel.detach();
        errorSink = null;
        moduleRequest = null;
        modules.close();
        foreach (id; subscriptions.keys)
            unsubscribe(id);
        makeSignal.release();
        connectSource.release();
        emitSource.release();
        closeSource.release();
        root.dispose();
        timers = heapify!later(cast(Timer[]) null);
        managedThreads.release();
        cleanup = null;
        checking = ready = deferred = null;
        wrapAsync.release();
        makeDriver.release();
    }
}

final class Connection
{
    private Runtime runtime;
    private int id;
    bool connected()
    {
        if (!runtime)
            return false;
        runtime.checkThread();
        return true;
    }

    void disconnect()
    {
        if (!connected)
            return;
        if (!runtime.machine.idle)
            runtime.cleanup[this] = &dispose;
        else
            dispose();
    }

    private void dispose()
    {
        if (!runtime)
            return;
        auto owner = runtime;
        owner.subscriptions[id].detach.call();
        owner.unsubscribe(id);
    }
}

@EventBinding final class Signal(Args...)
{
    alias Payload = Args;
    private Context context;
    private bool closing;
    private Table source;
    private bool collectibleObserver;
    private this(Context owner, Table source, bool collectibleObserver)
    {
        context = owner;
        this.source = source;
        this.collectibleObserver = collectibleObserver;
    }

    private Runtime owner()
    {
        ensure(context !is null && !closing, "Signal closed", Failure.invalidReference);
        context.runtime.machine.ownerCheck();
        return context.runtime;
    }

    Connection connect(void delegate(Args) listener)
    {
        auto rt = owner;
        ensure(listener !is null, "Empty listener");
        auto callback = rt.machine.bind(listener);
        scope (exit)
            callback.release();
        // This private factory synchronously admits exactly one subscription.
        rt.connectSource.call(source, callback);
        auto connection = new Connection;
        connection.runtime = rt;
        connection.id = rt.nextConnection;
        rt.subscriptions[connection.id].owner.ownedSubscriptions.remove(connection.id);
        context.ownedSubscriptions[connection.id] = true;
        rt.subscriptions[connection.id].owner = context;
        rt.subscriptions[connection.id].connection = connection;
        return connection;
    }

    Table observer()
    {
        owner();
        if (!collectibleObserver)
            return source.get!Table("event");
        auto get = source.get!Function("observer");
        scope (exit)
            get.release();
        return get.call!Table();
    }

    /// True only after collection of the last observer and release of all subscriptions/waits.
    bool abandoned()
    {
        owner();
        if (!collectibleObserver)
            return false;
        auto test = source.get!Function("abandoned");
        scope (exit)
            test.release();
        return test.call!bool();
    }

    void emit(Args args)
    {
        owner.emitSource.call(source, args);
    }

    /// Admit the entire listener batch or fail before scheduling any listener.
    /// Existing waiters already own their tasks. Only newly created jobs are returned.
    Task[] emitBounded(size_t limit, Args args)
    {
        auto rt = owner;
        ensure(!rt.dispatch, "Nested event admission");
        auto batch = Runtime.Dispatch(limit);
        rt.dispatch = &batch;
        scope (exit) rt.dispatch = null;
        rt.emitSource.call(source, args);
        return batch.listeners;
    }

    void close()
    {
        if (!context)
            return;
        auto rt = context.runtime;
        if (!rt.machine.idle)
        {
            closing = true;
            rt.cleanup[this] = &dispose;
        }
        else
            dispose();
    }

    private void dispose()
    {
        if (!context)
            return;
        auto rt = context.runtime;
        rt.checkThread();
        if (!rt.closed)
            rt.closeSource.call(source);
        source.release();
        source = Table.init;
        rt.cleanup.remove(this);
        context.sources.remove(this);
        context = null;
    }
}

// Keep library tests separate from consumer test builds.
version (MeykolauTests)  : unittest
{
    import std.exception : enforce, assertThrown;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    assertThrown!LuauException(rt.vm.close());
    auto ctx = rt.context.child();
    auto root = rt.start(q{
        local log = {"A"}
        local me = coroutine.running()
        local resume = coroutine.resume
        task.spawn(function()
            assert(not pcall(resume, me))
            assert(not pcall(coroutine.close, me))
            table.insert(log, "C")
        end)
        task.defer(function() table.insert(log, "D") end)
        table.insert(log, "B")
        local f = coroutine.wrap(function() return pcall(task.wait) end)
        assert(not f())
        assert(task.wait(1) == 1)
        assert(table.concat(log) == "ABCD")
    }, "ordering", ctx);
    auto first = rt.step(10, 10);
    enforce(root.status == TaskStatus.waiting, root.diagnostic);
    enforce(first.resumed == 2 && first.nextWake.get == 11);
    rt.step(10.5, 10);
    rt.step(11, 10);
    enforce(root.status == TaskStatus.completed, root.diagnostic);
    auto invalid = rt.start("coroutine.yield()", "yield");
    rt.step(12, 2);
    enforce(invalid.status == TaskStatus.failed);
    auto sleeper = rt.start("task.wait(100)", "sleeper", ctx);
    rt.step(12, 2);
    ctx.close();
    enforce(sleeper.status == TaskStatus.cancelled && rt.step(12, 1).pending == 0);
    assertThrown!LuauException(rt.step(11, 1));
}

version (unittest)
{
    private void worker(Completion!int sink, int value)
    {
        import core.thread : Thread;

        (new Thread({
                if (value < 0)
                    sink.fail("worker failure");
                else
                    sink.succeed(value + 1);
            })).start();
    }

    private Completion!int delayedToken;
    private void delayed(Completion!int sink)
    {
        delayedToken = sink;
    }

    unittest
    {
        import std.exception : enforce;
        import core.thread : Thread;
        import core.time : msecs;

        auto rt = new Runtime;
        scope (exit)
            rt.close();
        rt.registerAsync!worker("worker");
        rt.registerAsync!delayed("delayed");
        auto task = rt.start(q{
            assert(worker(41) == 42)
            assert(not pcall(worker, -1))
            assert(not coroutine.wrap(function() return pcall(worker, 0) end)())
            delayed()
        }, "worker");
        foreach (tick; 0 .. 1000)
        {
            rt.step(tick, 10);
            if (delayedToken || task.status == TaskStatus.failed)
                break;
            Thread.sleep(1.msecs);
        }
        enforce(delayedToken !is null, task.diagnostic);
        rt.close();
        enforce(!delayedToken.succeed(0) && delayedToken.cancelled);
        delayedToken = null;
    }
}

unittest
{
    import std.exception : enforce, assertThrown;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.addAlias("demo", "@project/lib");
    rt.addModule("@project/lib/flag.luau", "return false");
    rt.addModule("@project/lib/scoped.luau", "return function() return require('./flag') end");
    rt.addModule("@project/cycle.luau", "return require('./cycle')");
    rt.addModule("@project/bad.luau", "task.spawn(function() end)");
    auto task = rt.start(q{
        assert(require("@demo/flag") == false)
        assert(require("./lib/scoped")() == false)
        assert(not pcall(require, "./cycle"))
        assert(not pcall(require, "./bad"))
        assert(not pcall(require, "./bad"))
        assert(not pcall(require, "../escape"))
    }, "@project/main.luau");
    enforce(rt.step(0, 8).pending == 0);
    enforce(task.status == TaskStatus.completed, task.diagnostic);
}

unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    auto task = rt.start(q{
        local source = require("@std/signal").new()
        local total = 0
        local c = source.event:once(function(v) total += v end)
        source:emit(3)
        source:emit(4)
        local skipped = source.event:connect(function() total = -100 end)
        source:emit(8)
        skipped:disconnect()
        assert(total == 0 and c.connected)
        task.wait()
        assert(total == 3 and not c.connected)
        source:close()
    }, "@project/events.luau");
    rt.step(0, 20);
    rt.step(1, 20);
    enforce(task.status == TaskStatus.completed, task.diagnostic);
}

unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    auto task = rt.start(q{
        local s = require("@std/signal").new()
        task.defer(function() s:emit(12,nil,3) end)
        local a,b,c = s.event:wait(10)
        assert(a == 12 and b == nil and c == 3)
        assert(not pcall(function() s.event:wait(0) end))
        task.defer(function() s:close() end)
        assert(not pcall(function() s.event:wait() end))
    }, "@project/waits.luau");
    foreach (i; 0 .. 8)
        rt.step(i, 8);
    enforce(task.status == TaskStatus.completed, task.diagnostic);
}

version (unittest)
{
    @ScriptClass(Ownership.hostOwned)
    private class Gauge
    {
        @Expose Signal!int changed;
    }

    unittest
    {
        import std.exception : enforce, assertThrown;

        auto vm = new VM;
        scope (exit)
            vm.close();
        assertThrown!LuauException(vm.register!Gauge());
        auto rt = new Runtime;
        scope (exit)
            rt.close();
        rt.vm.register!Gauge();
        auto gauge = new Gauge;
        gauge.changed = rt.newSignal!int();
        scope (exit)
            gauge.changed.close();
        int count;
        auto connection = gauge.changed.connect((int n) { count += n; });
        scope (exit)
            connection.disconnect();
        rt.vm.setGlobal("gauge", gauge);
        auto task = rt.start(q{
            local event = gauge.changed
            assert(event.emit == nil)
            assert(not pcall(function() gauge.changed = event end))
            assert(event:wait() == 7)
        }, "@project/native.luau");
        rt.step(0, 8);
        gauge.changed.emit(7);
        enforce(count == 0 && connection.connected);
        rt.step(1, 8);
        enforce(count == 7 && task.status == TaskStatus.completed, task.diagnostic);
        connection.disconnect();
        enforce(!connection.connected);
    }
}

unittest
{
    import std.exception : assertThrown, enforce;

    RuntimeOptions options;
    options.maxTasks = 3;
    size_t errors;
    options.errorSink = (Diagnostic d) { enforce(d.message.length > 0); errors++; };
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    auto ctx = rt.context.child();
    auto nested = ctx.child();
    auto table = rt.vm.newTable();
    auto aliasRef = nested.references.keep(table);
    table.release();
    auto root = rt.start(q{
        local signal = require("@std/signal").new()
        local calls = 0
        local once = signal.event:once(function()
            calls += 1
            signal:emit()
            error("listener failed")
        end)
        local regular = signal.event:connect(function() calls += 1 end)
        local overflow = signal.event:connect(function() error("unreachable") end)
        assert(not pcall(function() signal:emit() end))
        assert(once.connected and calls == 0)
        overflow:disconnect()
        signal:emit()
        signal:emit() -- full queue, recoverable admission error
    }, "@project/quota.luau", nested);
    auto tick = rt.step(0, 1);
    enforce(tick.resumed == 1 && tick.ready == 2 && tick.budgetExhausted);
    enforce(root.status == TaskStatus.failed && errors == 1);
    rt.step(1, 8);
    enforce(errors == 2 && rt.stats.failed == 2 && rt.stats.pendingOperations == 0);
    ctx.close();
    enforce(rt.stats.connections == 0);
    assertThrown!LuauException(aliasRef.contains("gone"));
    auto timer = rt.start("task.wait(1000)", "timer");
    rt.step(2, 2);
    timer.cancellation.request();
    enforce(rt.step(3, 1).pending == 0 && timer.status == TaskStatus.cancelled);
}

unittest
{
    import std.exception : enforce, assertThrown;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.addModule("@project/Foo.luau", "return 1");
    assertThrown!LuauException(rt.addModule("@project/foo.luau", "return 1"));
    assertThrown!LuauException(rt.addModule("@project/Foo/init.luau", "return 1"));
    rt.addModule("@project/lib/inner.luau", "return 1");
    rt.addAlias("localLib", "@project/lib");
    int attempts;
    rt.vm.registerDelegate("attempt", () { attempts++; });
    rt.addModule("@project/count.luau", "attempt(); return nil");
    rt.addModule("@project/many.luau", "return 1,2");
    rt.addModule("@project/zero.luau", "return");
    auto task = rt.start(q{
        for _,name in {"./count","./count","./many","./zero","@localLib/../Foo",
            "./foo","/Foo","C:/Foo","./Foo.luau","https://example","./Foo\0a"} do
            assert(not pcall(require,name))
        end
        assert(require("@localLib/inner") == 1)
    }, "@project/main.luau");
    rt.step(0, 32);
    enforce(task.status == TaskStatus.completed && attempts == 1, task.diagnostic);
}

version (unittest)
{
    private void immediate(Completion!int sink, int n)
    {
        import std.exception : enforce;

        enforce(sink.succeed(n) && !sink.succeed(n + 1));
    }

    unittest
    {
        import std.exception : enforce;

        auto rt = new Runtime;
        scope (exit)
            rt.close();
        rt.registerAsync!immediate("immediate");
        rt.addModule("@project/check.luau", q{
            for _, fn in {task.spawn, task.defer} do
                assert(not pcall(fn, function() error("orphan") end))
            end
            assert(not pcall(task.delay, 1, function() end))
            assert(not pcall(task.wait))
            assert(not pcall(immediate, 0))
            return function(n) return immediate(n) end
        });
        auto task = rt.start(q{
            local f = require("./check")
            assert(f(23) == 23)
            local observed = {}
            for i=1,8 do
                task.delay(1, function(...)
                    assert(select("#",...) == 3)
                    local a,b,c = ...
                    assert(b == nil and c == 2*a)
                    table.insert(observed,a)
                end, i, nil, i*2)
            end
            task.wait(2)
            assert(table.concat(observed,",") == "1,2,3,4,5,6,7,8")
        }, "@project/main.luau");
        auto r = rt.step(0, 1);
        enforce(r.pendingExternal && r.pending == 1 && r.nextWake.isNull);
        r = rt.step(0, 1);
        enforce(!r.pendingExternal && r.nextWake.get == 1 && r.pending == 9);
        enforce(rt.step(1, 2).budgetExhausted);
        enforce(rt.step(1, 8).resumed == 6);
        enforce(rt.step(2, 2).pending == 0 && task.status == TaskStatus.completed, task.diagnostic);
    }
}

unittest
{
    import std.exception : enforce;

    // Repeated teardown must release both collector roots and scheduler ownership.
    foreach (cycle; 0 .. 200)
    {
        auto rt = new Runtime;
        scope (exit)
            rt.close();
        auto ctx = rt.context.child();
        auto baseline = rt.vm.referenceCount;
        auto entry = rt.start(q{
            local s = require("@std/signal").new()
            local count = 0
            for i=1,10 do s.event:once(function() count += 1 end) end
            s:emit()
            task.wait()
            assert(count == 10)
            s:close()
        }, "@project/lifetime.luau", ctx);
        rt.step(0, 16);
        enforce(rt.step(1, 16).pending == 0 && entry.status == TaskStatus.completed,
                entry.diagnostic);
        ctx.close();
        rt.vm.collect();
        auto state = rt.stats;
        enforce(!state.tasks && !state.ready && !state.timers && !state.waiters
                && !state.connections && !state.pendingOperations && state.vm.references == baseline);
    }
}

unittest
{
    import std.exception : assertThrown, enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.vm.registerDelegate("probe", () {
        assertThrown!LuauException(rt.vm.close());
        assertThrown!LuauException(rt.close());
        assertThrown!LuauException(rt.step(1, 1));
        assertThrown!LuauException(rt.start("return", "nested"));
    });
    rt.vm.execute("probe()", "synchronous.luau");
    auto task = rt.start("probe(); task.wait()", "managed.luau");
    rt.step(0, 1);
    rt.step(1, 1);
    enforce(task.status == TaskStatus.completed && rt.vm.phase == Phase.running);
    assertThrown!LuauException(rt.vm.close());
}

version (unittest)
{
    private Completion!string mailboxTest;
    private void hold(Completion!string sink)
    {
        mailboxTest = sink;
    }

    unittest
    {
        import std.exception : enforce, assertThrown;

        foreach (iteration; 0 .. 12)
        {
            RuntimeOptions options;
            options.maxPending = 1;
            options.completionBytes = 4;
            auto rt = new Runtime(options);
            scope (exit)
                rt.close();
            rt.registerAsync!hold("hold");
            rt.addModule("@project/catalog.luau", "return {name='cached'}");
            auto child = rt.context.child();
            auto table = rt.vm.newTable();
            auto saved = child.references.keep(table);
            table.release();
            auto waiting = rt.start("assert(require('./catalog').name == 'cached'); hold()",
                    "@project/main.luau", child);
            rt.step(0, 1);
            auto sink = mailboxTest;
            mailboxTest = null;
            enforce(sink !is null && rt.stats.pendingOperations == 1);
            auto queue = rt.start(q{
                local signal = require("@std/signal").new()
                signal.event:connect(function() task.wait(100) end)
                signal:emit()
                assert(not pcall(hold))
                task.wait(100)
            }, "@project/queue.luau", child);
            rt.step(0, 1);
            enforce(rt.stats.ready == 1 && rt.stats.connections == 1);
            if (iteration % 2 == 0)
            {
                enforce(sink.succeed("1234") && rt.stats.queuedBytes == 4);
                child.close();
                enforce(rt.stats.queuedBytes == 0 && rt.stats.peakQueuedBytes == 4);
            }
            rt.close();
            enforce(waiting.status == TaskStatus.cancelled && queue.status == TaskStatus.cancelled);
            enforce(!sink.succeed("late") && sink.cancelled);
            assertThrown!LuauException(saved.contains("name"));
            saved.release();
        }
    }
}

unittest
{
    import std.exception : enforce;

    RuntimeOptions options;
    options.maxTasks = 5;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    auto ctx = rt.context.child();
    auto job = rt.start(q{
        local function spawn()
            task.spawn(spawn)
        end
        for _, seconds in {-1, 0/0, math.huge} do assert(not pcall(task.delay, seconds, spawn)) end
        local cancelled = task.delay(1, function() error("cancelled timer ran") end)
        task.cancel(cancelled)
        task.cancel(cancelled)
        spawn()
    }, "recursive", ctx);
    auto report = rt.step(0, 24);
    enforce(job.status == TaskStatus.completed && report.resumed == 24
            && report.budgetExhausted && report.ready == 1);
    ctx.close();
    enforce(rt.step(1, 2).pending == 0 && rt.stats.timers == 0);
    auto overflow = rt.start("assert(not pcall(task.wait, 1.7e308))", "overflow");
    rt.step(1.7e308, 1);
    enforce(overflow.status == TaskStatus.completed, overflow.diagnostic);
}

unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    auto task = rt.start(q{
        local src = require("@std/signal").new()
        local log = {}
        local first = src.event:connect(function(n)
            table.insert(log,"a"..n)
            task.wait(1)
            table.insert(log,"done"..n)
        end)
        src:emit(1)
        local second = src.event:connect(function(n) table.insert(log,"b"..n) end)
        task.wait()
        first:disconnect()
        src:emit(2)
        src:emit(3)
        task.wait(2)
        assert(table.concat(log,",") == "a1,b2,b3,done1")
        second:disconnect()
        local waiter = task.spawn(function() src.event:wait(); error("resumed cancelled waiter") end)
        task.wait()
        task.cancel(waiter)
        src:emit(4)
        src:close()
        assert(waiter.status == "cancelled")
    }, "delivery");
    rt.step(0, 32);
    rt.step(0, 32);
    rt.step(1, 32);
    rt.step(2, 32);
    rt.step(3, 32);
    enforce(task.status == TaskStatus.completed && rt.stats.pendingOperations == 0
            && rt.stats.waiters == 0 && rt.stats.failed == 0, task.diagnostic);
}

unittest
{
    import std.exception : enforce;

    RuntimeOptions options;
    options.maxTimers = 1;
    options.maxQueuedEvents = 1;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    auto task = rt.start(q{
        local s = require("@std/signal").new()
        local n = 0
        local first = s.event:connect(function() n += 1 end)
        local extra = s.event:connect(function() n += 1 end)
        assert(not pcall(s.emit,s))
        extra:disconnect()
        s:emit()
        assert(not pcall(s.emit,s))
        local sleeper = task.delay(999,function() error("cancelled") end)
        assert(not pcall(task.wait,0))
        task.cancel(sleeper)
        task.wait(0)
        assert(n == 1)
        first:disconnect()
        s:close()
    }, "limits");
    rt.step(0, 1);
    enforce(rt.stats.queuedEvents == 1 && rt.stats.timers == 1);
    rt.step(1, 16);
    enforce(task.status == TaskStatus.completed && !rt.stats.queuedEvents
            && !rt.stats.timers, task.diagnostic);
}

version (unittest)
{
    // Sweep the production callback, module loader, signal admission and worker
    // result paths together. Each run starts with an independent heap and mailbox.
    unittest
    {
        import std.exception : enforce;

        bool finished;
        foreach (ordinal; 1 .. 2048)
        {
            auto rt = new Runtime;
            scope (exit)
                rt.close();
            rt.registerAsync!hold("hold");
            rt.addModule("@project/mod.luau", "local t=table.create(64,'x'); return t");
            auto ctx = rt.context.child();
            auto task = rt.start(q{
                local m = require("./mod")
                assert(m[64] == "x")
                local s = require("@std/signal").new()
                local hits = 0
                for i=1,5 do s.event:once(function() hits += 1 end) end
                s:emit()
                assert(hold() == "done")
                assert(hits == 5)
                s:close()
            }, "@project/entry.luau", ctx);
            auto target = rt.vm.growthAttempts + ordinal;
            rt.vm.failGrowth(target);
            try
            {
                rt.step(0, 32);
                if (mailboxTest)
                    mailboxTest.succeed("done");
                rt.step(1, 32);
            }
            catch (LuauException ex)
            {
                if (rt.vm.phase == Phase.closed)
                {
                    if (mailboxTest)
                    {
                        enforce(!mailboxTest.succeed("late"));
                        mailboxTest = null;
                    }
                    continue;
                }
                enforce(rt.vm.growthAttempts >= target, ex.msg);
            }
            auto hit = rt.vm.growthAttempts >= target;
            rt.vm.failGrowth(0);
            enforce(!rt.modules.initializing);
            if (!hit)
            {
                enforce(task.status == TaskStatus.completed, task.diagnostic);
                enforce(rt.stats.connections == 0 && rt.stats.queuedBytes == 0);
                finished = true;
            }
            ctx.close();
            enforce(rt.stats.tasks == 0 && rt.stats.pendingOperations == 0
                    && rt.stats.waiters == 0 && rt.stats.connections == 0
                    && rt.stats.queuedEvents == 0);
            rt.close();
            if (mailboxTest)
            {
                enforce(!mailboxTest.succeed("late"));
                mailboxTest = null;
            }
            if (finished)
                break;
        }
        enforce(finished, "Runtime fault sweep did not reach a clean run");
    }
}

unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.vm.register!Gauge();
    auto gauge = new Gauge;
    auto notices = rt.newSignal!Gauge();
    scope (exit)
        notices.close();
    rt.vm.registerDelegate("watch", () { return notices; });
    rt.vm.setGlobal("gauge", gauge);
    auto task = rt.start(q{
        local event = watch()
        local value = event:wait(1)
        assert(not pcall(function() return value.changed end))
        local ok, message = pcall(function() event:wait(1) end)
        assert(not ok and string.find(tostring(message),"timed out",1,true))
    }, "native-payload");
    rt.step(0, 8);
    notices.emit(gauge);
    rt.vm.invalidate(gauge);
    rt.step(1, 8);
    rt.step(2, 8);
    enforce(task.status == TaskStatus.completed && !rt.stats.waiters, task.diagnostic);
    auto cancelled = rt.start(q{
        local me
        me = task.spawn(function() task.cancel(me); task.wait(0) end)
        task.wait()
        assert(me.status == "cancelled")
        task.cancel(me)
    }, "self");
    rt.step(3, 8);
    rt.step(4, 8);
    enforce(cancelled.status == TaskStatus.completed, cancelled.diagnostic);
}

version (unittest)
{
    unittest
    {
        import core.sync.semaphore : Semaphore;
        import core.thread : Worker = Thread;
        import std.exception : enforce;

        foreach (cycle; 0 .. 16)
        {
            auto rt = new Runtime;
            scope (exit)
                rt.close();
            rt.registerAsync!hold("hold");
            auto task = rt.start("hold()", "late.luau");
            rt.step(0, 1);
            auto entered = new Semaphore;
            auto proceed = new Semaphore;
            auto token = mailboxTest;
            mailboxTest = null;
            bool accepted = true;
            auto thread = new Worker({
                entered.notify();
                proceed.wait();
                accepted = token.succeed("late");
            });
            thread.start();
            entered.wait();
            rt.close();
            proceed.notify();
            thread.join();
            enforce(!accepted && task.status == TaskStatus.cancelled && token.cancelled);
        }
    }

    unittest
    {
        import std.exception : enforce, assertThrown;
        import std.algorithm : canFind;

        RuntimeOptions options;
        options.modules.count = 3; // includes @std/signal
        options.modules.sourceBytes = 4;
        options.modules.totalBytes = 7;
        options.maxConnections = 1;
        auto rt = new Runtime(options);
        scope (exit)
            rt.close();
        assertThrown!LuauException(rt.addModule("@project/stub.luau",
                rt.analysisFiles["std/signal.luau"]));
        rt.addModule("@project/a.luau", "abcd");
        assertThrown!LuauException(rt.addModule("@project/b.luau", "abcd"));
        assertThrown!LuauException(rt.addModule("@project/b.luau", "abcde"));
        rt.addModule("@project/b.luau", "abc");
        assertThrown!LuauException(rt.addModule("@project/c.luau", ""));
        rt.registerAsync!hold("hold");
        rt.vm.registerDelegate("privateError", delegate void() {
            throw new Exception("/private/secret");
        });
        rt.vm.registerDelegate("deny", delegate void() {
            throw new LuauException(Failure.permission, "Denied");
        });
        rt.vm.registerDelegate("expectInt", delegate int(int n) { return n; });
        string[] scripts = [
            "error({})", "privateError()", "deny()", "expectInt(false)",
            "require('./missing')",
            "local s=require('@std/signal').new(); for i=1,2 do s.event:connect(function() end) end",
            "hold()"
        ];
        Failure[] kinds = [
            Failure.runtime, Failure.nativeFailure, Failure.permission,
            Failure.argument, Failure.moduleLoad, Failure.limit,
            Failure.asyncOperation
        ];
        foreach (i, script; scripts)
        {
            auto ctx = rt.context.child();
            auto task = rt.start(script, "@project/problem.luau", ctx);
            rt.step(i, 8);
            if (mailboxTest)
            {
                enforce(mailboxTest.fail("device offline"));
                mailboxTest = null;
                rt.step(i, 8);
            }
            enforce(task.status == TaskStatus.failed
                    && task.details.kind == kinds[i], task.diagnostic);
            enforce(task.details.source == "@project/problem.luau" && task.details.taskId > 0);
            enforce(task.details.trace.canFind("@project/problem.luau:1")
                    && task.details.line == 1 && task.details.contextId > 0, task.details.trace);
            enforce(!task.diagnostic.canFind("/private/"));
            ctx.close();
            enforce(!rt.stats.connections && !rt.stats.pendingOperations);
        }
        assertThrown!LuauException(rt.registerAsync!hold("late"));
    }
}

unittest
{
    import std.exception : enforce, assertThrown;

    RuntimeOptions options;
    options.maxContexts = 3;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    auto child = rt.context.child();
    auto nested = child.child();
    assertThrown!LuauException(nested.child());
    enforce(rt.stats.contexts == 3);
    auto job = rt.start("task.wait(20)", "@project/wait.luau", nested);
    rt.step(0, 1);
    enforce(rt.stats.waitingTasks == 1 && rt.stats.loadedModules == 1);
    child.close();
    enforce(job.status == TaskStatus.cancelled && !rt.stats.waitingTasks && rt.stats.contexts == 1);
    rt.context.child().close();
    assertThrown!LuauException(nested.child());
}

version (unittest)
{
    unittest
    {
        import std.conv : to;
        import std.exception : enforce;
        import std.random : Random, uniform;

        auto rt = new Runtime;
        scope (exit)
            rt.close();
        rt.registerAsync!hold("hold");
        rt.addModule("@project/dir/item.luau", "return false");
        rt.addAlias("data", "@project/dir");
        Random rng = Random(32777);
        foreach (iteration; 0 .. 80)
        {
            auto path = "@data/";
            foreach (i; 0 .. uniform(0, 6, rng))
                path ~= uniform(0, 2, rng) ? "./" : "x/../";
            auto task = rt.start("assert(require('" ~ path ~ "item') == false); hold()",
                    "@project/entry.luau");
            rt.step(iteration, 1);
            auto sink = mailboxTest;
            mailboxTest = null;
            enforce(sink !is null);
            bool delivered = uniform(0, 2, rng) != 0;
            if (delivered)
                enforce(sink.succeed("ok"));
            bool cancelled = uniform(0, 2, rng) != 0;
            if (cancelled)
                task.cancellation.request();
            if (!delivered && !cancelled)
                enforce(sink.succeed("ok"));
            rt.step(iteration, 2);
            enforce(task.status == (cancelled ? TaskStatus.cancelled
                    : TaskStatus.completed), task.diagnostic);
            enforce(!sink.succeed("duplicate")
                    && !rt.stats.pendingOperations && !rt.stats.queuedBytes);
        }
    }
}

unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.addModule("@project/broken.luau", "local valid = 1\nerror({})");
    foreach (i; 0 .. 2)
    {
        auto task = rt.start("require('./broken')", "@project/entry.luau");
        rt.step(i, 1);
        enforce(task.status == TaskStatus.failed && task.details.kind == Failure.moduleLoad);
        enforce(task.details.source == "@project/broken.luau"
                && task.details.line == 2, task.details.trace);
        enforce(rt.stats.failedModules == 1);
    }
}

unittest
{
    import std.exception : enforce, assertThrown;

    RuntimeOptions options;
    options.maxTasks = 3;
    options.maxTimers = options.maxQueuedEvents = 1;
    options.vm.limits.references = 40;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    rt.vm.collect();
    auto baseline = rt.stats;
    foreach (i; 0 .. 40)
    {
        auto ctx = rt.context.child();
        auto signal = rt.newSignal!int(ctx);
        int delivered;
        auto conn = signal.connect((int value) { delivered += value; });
        signal.emit(1);
        ctx.close();
        ctx.close();
        conn.disconnect();
        enforce(!conn.connected && !delivered);
        rt.step(i, 4);
        rt.vm.collect();
        enforce(rt.stats.vm.references == baseline.vm.references
                && rt.stats.connections == 0
                && rt.stats.vm.callbacks == baseline.vm.callbacks && rt.stats.tasks == 0);
    }
    auto job = rt.start(q{
        local s = require("@std/signal").new()
        local full = require("@std/signal").new()
        full.event:once(function() end)
        task.defer(function() full:emit(); s:close() end)
        local ok, message = pcall(function() s.event:wait(9) end)
        assert(not ok and string.find(tostring(message),"Signal closed",1,true))
    }, "pressure");
    rt.step(40, 1);
    rt.step(41, 10);
    enforce(job.status == TaskStatus.completed, job.diagnostic);
    enforce(!rt.stats.connections && !rt.stats.waiters && !rt.stats.timers
            && !rt.stats.queuedEvents);
}

unittest
{
    import std.exception : enforce, assertThrown;
    import core.thread : Worker = Thread;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    int called;
    rt.vm.registerDelegate("work", () { ++called; Worker.sleep(20.msecs); });
    auto first = rt.start("work()", "first");
    auto second = rt.start("work()", "second");
    auto third = rt.start("work()", "third");
    auto zero = rt.step(0, StepBudget(0, 100.msecs));
    enforce(!zero.resumed && zero.ready == 3 && zero.budgetExhausted);
    assertThrown!LuauException(rt.step(0, StepBudget(1, Duration.zero)));
    auto limited = rt.step(0, StepBudget(3, 32.msecs));
    enforce(limited.budgetExhausted && limited.resumed < 3
            && called <= limited.resumed && third.status == TaskStatus.ready);
    enforce(first.status == TaskStatus.completed);
    enforce(second.status != TaskStatus.failed);
    auto recovered = rt.step(0, StepBudget(3, 500.msecs));
    enforce(recovered.pending == 0 && third.status == TaskStatus.completed && called <= 3);
    auto ctx = rt.context.child();
    auto signal = rt.newSignal!int(ctx);
    auto conn = signal.connect((int x) { ctx.requestClose(); });
    signal.emit(17);
    rt.step(0, 2);
    rt.step(0, 0);
    enforce(!conn.connected && rt.stats.contexts == 1);
}

unittest
{
    import std.exception : enforce, assertThrown;
    import std.algorithm : canFind;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    auto privateRt = new Runtime;
    scope (exit)
        privateRt.close();
    privateRt.addModule("@project/privateKeys.luau", "return 'uniquePrivateMarker'");
    rt.addModule("@project/leaf.luau", "return 'outer'");
    rt.addModule("@project/pkg/leaf.luau", "return 17");
    rt.addModule("@project/pkg/init.luau", "return {require('@self/leaf'),require('./leaf')}");
    rt.addModule("@project/plain.luau", "return require('@self/leaf')");
    assertThrown!LuauException(rt.addAlias("SeLf", "@project/pkg"));
    auto files = rt.analysisFiles();
    enforce("project/privateKeys.luau" !in files
            && "project/privateKeys.luau" in privateRt.analysisFiles());
    foreach (text; files)
        enforce(!text.canFind("uniquePrivateMarker"));
    auto job = rt.start(q{
        local m = require("./pkg")
        assert(m[1] == 17 and m[2] == "outer" and m == require("@project/pkg"))
        local ok, err = pcall(require,"./plain")
        assert(not ok and string.find(tostring(err),"@self requires",1,true))
    }, "@project/main.luau");
    rt.step(0, 2);
    enforce(job.status == TaskStatus.completed, job.diagnostic);
}

unittest
{
    import std.exception : enforce;

    RuntimeOptions options;
    options.maxTimers = options.maxQueuedEvents = 1;
    options.maxTasks = 2;
    options.vm.limits.references = 40;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    auto owner = rt.context.child();
    auto source = rt.newSignal!int(owner);
    auto observer = source.observer();
    scope (exit)
        observer.release();
    auto watch = rt.vm.bind(() => observer);
    scope (exit)
        watch.release();
    rt.vm.install("watch", watch);
    auto waiter = rt.start(q{
        local event = watch()
        assert(rawequal(event,watch()) and event.close == nil and event.emit == nil)
        assert(not pcall(rawset,event,"close",function() end))
        local ok,msg = pcall(function() event:wait(90) end)
        assert(not ok and string.find(tostring(msg),"Signal closed",1,true))
    }, "observer");
    rt.step(0, 1);
    enforce(rt.stats.waiters == 1);
    auto other = rt.newSignal!int();
    int received;
    auto listener = other.connect((int n) { received += n; });
    other.emit(42);
    Table[] full;
    while (rt.vm.referenceCount < options.vm.limits.references)
        full ~= observer.retain();
    enforce(rt.stats.tasks == 2 && rt.stats.queuedEvents == 1);
    owner.close();
    enforce(!rt.stats.waiters && !rt.stats.timers && rt.stats.tasks == 2
            && rt.stats.queuedEvents == 1);
    foreach (ref t; full)
        t.release();
    rt.step(1, 2);
    enforce(waiter.status == TaskStatus.completed && received == 42, waiter.diagnostic);
    other.emit(1);
    listener.disconnect();
    enforce(!rt.stats.queuedEvents && !rt.stats.tasks && !rt.stats.ready);
}

unittest
{
    import std.exception : enforce;
    import core.thread : Worker = Thread;

    RuntimeOptions options;
    int errors;
    options.errorSink = (Diagnostic d) {
        ++errors;
        throw new Exception("observer failed");
    };
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    rt.vm.registerDelegate("slow", delegate void() { Worker.sleep(50.msecs); });
    rt.addModule("@project/slow.luau", "slow(); return 5");
    auto first = rt.start("pcall(require, './slow')", "@project/entry.luau");
    auto later = rt.start("return 4", "next");
    auto report = rt.step(0, StepBudget(2, 20.msecs));
    enforce(report.resumed == 1 && report.ready == 1 && report.budgetExhausted);
    enforce(first.status == TaskStatus.completed && errors == 0);
    rt.step(0, 1);
    enforce(later.status == TaskStatus.completed);
}

unittest
{
    import std.exception : enforce;

    RuntimeOptions limits;
    limits.modules.aliases = 1;
    limits.modules.dependencyDepth = 1;
    limits.modules.sourceBytes = 100;
    auto rt = new Runtime(limits);
    scope (exit)
        rt.close();
    rt.addAlias("pkg", "@project");
    try
    {
        rt.addAlias("second", "@project");
        enforce(false);
    }
    catch (LuauException e)
    {
        enforce(e.msg == "Module alias limit");
    }
    rt.addModule("@project/two.luau", "return false");
    rt.addModule("@project/one.luau", "return require('./two')");
    try
    {
        rt.addModule("@project/huge.luau", (new char[101]).idup);
        enforce(false);
    }
    catch (LuauException e)
    {
        enforce(e.diagnostic.kind == Failure.limit);
    }
    auto task = rt.start(q{
        for i=1,2 do
            local ok,err = pcall(require,"@pkg/one")
            assert(not ok and string.find(tostring(err),"dependency depth limit",1,true))
        end
        assert(require("@pkg/two") == false)
    }, "@project/start.luau");
    rt.step(0, 4);
    enforce(task.status == TaskStatus.completed && rt.stats.failedModules == 1, task.diagnostic);
}

unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    auto source = rt.newSignal!int();
    auto observer = source.observer();
    scope (exit)
        observer.release();
    auto watch = rt.vm.bind(() => observer);
    scope (exit)
        watch.release();
    rt.vm.install("watch", watch);
    auto conn = source.connect((int value) {});
    Task caller, waiting;
    rt.vm.registerDelegate("retire", () {
        caller.cancellation.request();
        waiting.cancel();
        conn.disconnect();
        source.close();
    });
    waiting = rt.start("watch():wait(100)", "waiting");
    caller = rt.start("retire()", "caller");
    auto third = rt.start("return 7", "third");
    rt.step(0, 8);
    enforce(waiting.status == TaskStatus.cancelled && caller.status == TaskStatus.cancelled
            && caller.details.kind == Failure.cancelled && third.status == TaskStatus.completed);
    enforce(rt.stats.timers == 0 && rt.stats.waiters == 0 && !conn.connected
            && rt.stats.connections == 0);
}

unittest
{
    import std.exception : enforce;

    auto r = new Runtime;
    scope (exit)
        r.close();
    auto ctx = r.context.child();
    int calls;
    r.vm.registerDelegate("record", (int n) { calls += n; });
    auto entry = r.vm.execute!Function("return function(a,empty,b) assert(empty==nil); record(a+b); task.spawn(function() task.wait(5); record(100) end); error('entry failed') end",
            "entry");
    scope (exit)
        entry.release();
    auto task = r.schedule(ctx, entry, 2, Value(null), 3);
    task.closeOwnerOnFailure();
    enforce(calls == 0);
    r.step(0, 10);
    r.step(6, 10);
    enforce(calls == 5 && task.status == TaskStatus.failed && !r.stats.tasks && r
            .stats.contexts == 1);
}

unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    import std.algorithm : canFind;

    rt.addModule("@project/subscription.luau",
            "local s=require('@std/signal').new(); s.event:connect(function() end); return true");
    auto task = rt.start("return require('./subscription')", "@project/entry.luau");
    rt.step(0, 4);
    enforce(task.status == TaskStatus.failed && !rt.stats.connections
            && task.diagnostic.canFind("Subscriptions unavailable during module initialization"),
            task.diagnostic);
}

unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.addModule("@project/saved.luau", "return {}");
    auto task = rt.start(q{
        local saved = require("./saved")
        local waiting = task.spawn(function()
            saved.thread = coroutine.running()
            task.wait(900)
        end)
        task.checkpoint()
        assert(coroutine.status(saved.thread) == "suspended")
        task.cancel(waiting)
        assert(task.join(waiting) == "cancelled" and coroutine.status(saved.thread) == "dead")
        local peer = task.spawn(function() task.checkpoint() end)
        assert(task.join(peer) == "completed")
        assert(coroutine.finally == nil)
    }, "@project/probe.luau");
    foreach (i; 0 .. 8)
        rt.step(i, 8);
    enforce(task.status == TaskStatus.completed, task.diagnostic);
}

@ScriptClass(Ownership.hostOwned)
private class OwnedProbe
{
    @Expose int value = 7;
    @Expose @Query int read()
    {
        return value;
    }

    @Expose void reset()
    {
        value = 0;
    }
}

unittest
{
    import std.exception : enforce, assertThrown;

    auto rt = new Runtime;
    auto vm = rt.vm;
    scope (exit)
        rt.close();
    vm.register!OwnedProbe();
    auto parent = rt.context.child();
    auto child = parent.child();
    auto probe = child.objects.adopt(new OwnedProbe);
    vm.setGlobal("probe", probe);
    int effects, retired, signals;
    vm.registerDelegate("touch", () { ++effects; });
    auto d = Declaration("manualEffect", apiType!bool);
    d.kind = MemberKind.function_;
    vm.registerManual(d, (c) { ++effects; c.append(true); });
    vm.registerDelegate("acquire", delegate void() {
        rt.executingTask.own({
            ++retired;
            throw new Exception("native cleanup failure");
        });
    });
    rt.addModule("@project/unused.luau", "return 25");
    auto waiting = rt.start("acquire(); task.wait(60)", "holding", child);
    waiting.onFinish((status) nothrow{
        if (status == TaskStatus.cancelled)
            ++signals;
    });
    rt.step(0, 1);
    auto approve = vm.execute!Function("return function() return probe:read()==7 end", "query");
    scope (exit)
        approve.release();
    enforce(rt.decide(approve));
    foreach (body; [
        "touch()", "manualEffect()", "probe:reset()", "probe.value = 9",
        "require('@project/unused')"
    ])
    {
        auto f = vm.execute!Function(
                "return function() pcall(function() " ~ body ~ " end); return true end", "decision");
        scope (exit)
            f.release();
        assertThrown!LuauException(rt.decide(f));
    }
    enforce(!effects && probe.value == 7);
    vm.execute("touch(); probe.value = 11", "normal");
    enforce(effects == 1 && probe.value == 11);
    auto early = parent.own({ ++retired; });
    early.close();
    early.close();
    auto conn = rt.newSignal!int(child);
    auto saved = conn.observer();
    scope (exit)
        saved.release();
    child.own({ ++retired; rt.step(0, 1); });
    parent.own({ ++retired; vm.execute("touch()", "cleanup"); });
    parent.own({ ++retired; throw new Exception("teardown failure"); });
    parent.requestClose();
    assertThrown!LuauException(child.child());
    rt.step(0, 0);
    parent.close();
    enforce(retired == 5 && signals == 1 && waiting.status == TaskStatus.cancelled);
    enforce(rt.stats.cleanupFailures == 4 && !rt.stats.tasks && rt.stats.contexts == 1);
    enforce(effects == 1
            && !vm.execute!bool("return (pcall(function() return probe.value end))", "revoked"));
    rt.close();
    enforce(rt.cleanupFailures == 4 && !waiting.cancellation.requested);
}

unittest
{
    import std.exception : enforce;
    import core.thread : Worker = Thread;
    import core.sync.barrier : Barrier;

    RuntimeOptions options;
    options.wake = new WakeSignal;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    import std.exception : assertThrown;

    assertThrown!LuauException(options.wake.wait(-1.msecs));
    auto token = rt.start("task.wait(10)", "waiter").cancellation;
    rt.step(0, 1);
    auto gate = new Barrier(2);
    auto worker = new Worker({ gate.wait(); token.request(); });
    worker.start();
    gate.wait();
    enforce(options.wake.wait(2000.msecs));
    worker.join();
    rt.step(0, 1);
    enforce(!rt.stats.tasks && !rt.hasImmediateWork);
    auto mailbox = new Mailbox(100, options.wake);
    auto a = new Completion!int(mailbox, 1);
    auto b = new Completion!int(mailbox, 2);
    enforce(a.succeed(1) && b.succeed(2) && !a.succeed(1));
    enforce(options.wake.wait(10.msecs) && !options.wake.wait(1.msecs));
    enforce(mailbox.pop() == 1 && mailbox.pop() == 2);
    // Publish into a queue being drained, then across the empty transition.
    auto c = new Completion!int(mailbox, 3);
    auto d = new Completion!int(mailbox, 4);
    auto e = new Completion!int(mailbox, 5);
    enforce(c.succeed(3) && options.wake.wait(10.msecs));
    auto sender = new Worker({
        gate.wait();
        enforce(d.succeed(4));
        gate.wait();
        gate.wait();
        enforce(e.succeed(5));
    });
    sender.start();
    gate.wait();
    gate.wait();
    enforce(mailbox.pop() == 3 && mailbox.pop() == 4 && !options.wake.wait(1.msecs));
    gate.wait();
    enforce(options.wake.wait(2000.msecs) && mailbox.pop() == 5);
    sender.join();
    auto pending = new Completion!int(mailbox, 6);
    mailbox.detach();
    enforce(!pending.succeed(3) && !options.wake.wait(1.msecs));
}

unittest
{
    import std.exception : enforce, assertThrown;
    auto rt = new Runtime;
    scope (exit) rt.close();
    auto s = rt.newSignal!int();
    int total;
    auto a = s.connect((v) { total += v; });
    auto b = s.connect((v) { total += v; });
    assertThrown!LuauException(s.emitBounded(1, 2));
    enforce(!rt.stats.tasks);
    auto tasks = s.emitBounded(2, 3);
    enforce(tasks.length == 2);
    b.disconnect();
    rt.step(0, 10);
    enforce(total == 3);
    a.disconnect();
    enforce(!s.emitBounded(0, 1).length);
}

unittest
{
    import std.exception : enforce;
    auto rt = new Runtime;
    scope (exit) rt.close();
    rt.addModule("@project/example.luau", "return {}");
    bool valid = true;
    rt.resolveModuleHandles((handle) {
        ensure(valid, "Retired module");
        return "@project/example";
    });
    rt.vm.register!ModuleToken();
    auto token = new ModuleToken;
    rt.vm.setGlobal("token", token);
    enforce(rt.vm.execute!bool("return require(token) == require('@project/example')", "alias"));
    valid = false;
    enforce(rt.vm.execute!bool("return not pcall(require,token)", "revoked"));
}

@ScriptClass(Ownership.scriptOwned) private final class ModuleToken {}
