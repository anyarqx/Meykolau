module meykolau.runtime;

import meykolau.compiler;
import meykolau.vm;
import meykolau.async;
import meykolau.modules;
import meykolau.project;
import meykolau.schema;
import std.traits : Parameters;
import std.math : isFinite;
import std.sumtype : SumType, match;
import std.typecons : Nullable;
import std.algorithm : sort;
import core.time : Duration, hnsecs, MonoTime, msecs;
import std.container.binaryheap : BinaryHeap, heapify;

/// State of a task. The last three are final.
enum TaskStatus
{
    ready,
    running,
    waiting,
    completed,
    failed,
    cancelled
}

/// How much work one `Runtime.step` may start.
struct StepBudget
{
    /// Tasks to resume. Zero only polls.
    uint resumes;
    /// Stops new admissions. A task that already runs keeps its own limit.
    Duration elapsed = 1000.msecs;
    /// Execution limit of each resume in this step. It can only tighten `Limits.deadline`.
    Duration perResume = Duration.max;
}

/// What a step did and what remains.
struct StepResult
{
    /// Tasks that ran.
    uint resumed;
    /// Tasks that are alive, and how many of them can run now.
    size_t pending, ready;
    /// Time of the next timer, on the clock passed to `step`.
    Nullable!double nextWake;
    /// Work was left behind because a budget ran out. Step again soon.
    bool budgetExhausted;
    /// At least one operation waits for a `Completion`.
    bool pendingExternal;
}

/// Configuration of a `Runtime`. Every maximum counts live items.
struct RuntimeOptions
{
    VMOptions vm;
    ModuleLimits modules;
    /// Signalled when another thread completes or cancels something.
    WakeSignal wake;
    /// Compile entries and modules with `CompileOptions.releaseProfile`.
    bool releaseCompileProfile;
    /// Receives each task failure once. It runs on the owner thread, inside `step`.
    void delegate(Diagnostic) errorSink;
    uint maxContexts = 1024;
    /// Subscriptions of the runtime, and native resources of each owner.
    uint maxConnections = 2048;
    /// Asynchronous operations without a delivered result.
    uint maxPending = 256;
    /// Payload bytes of results that wait for delivery.
    size_t completionBytes = 1 << 20;
    uint maxTasks = 1024;
    uint maxTimers = 1024;
    /// Listener calls and signal waits that were triggered and have not run.
    uint maxQueuedEvents = 1024;
}

private struct Links(T)
{
    T older, newer;
}

/// Values of one owner in admission order, linked through the named member of each value.
/// Retirement starts from the newest, so a value can rely on the ones that existed before it.
private struct Owned(T, string links = "siblings")
{
    T newest;
    uint length;

    @disable this(this);

    private static ref Links!T of(T item)
    {
        return __traits(getMember, item, links);
    }

    void add(T item)
    {
        of(item).older = newest;
        if (newest)
            of(newest).newer = item;
        newest = item;
        ++length;
    }

    void remove(T item)
    {
        auto link = of(item);
        if (link.newer)
            of(link.newer).older = link.older;
        else
            newest = link.older;
        if (link.older)
            of(link.older).newer = link.newer;
        of(item) = Links!T.init;
        --length;
    }

    /// Take every value out in admission order.
    void drain(scope void delegate(T) visit)
    {
        auto item = newest;
        while (item && of(item).older)
            item = of(item).older;
        while (item)
        {
            auto next = of(item).newer;
            remove(item);
            visit(item);
            item = next;
        }
    }
}

/// Native cleanup that belongs to a context or to a task. It runs once, at an early
/// `close` or when the owner ends.
final class OwnedResource
{
    private Runtime runtime;
    private void delegate() dispose;
    private Owned!OwnedResource* home;
    private Links!OwnedResource siblings;

    private this(Runtime rt, ref Owned!OwnedResource owner, void delegate() release)
    {
        rt.requireMutation();
        require(release && owner.length < rt.maxConnections, Failure.limit, "OwnedResource limit");
        runtime = rt;
        dispose = release;
        home = &owner;
        owner.add(this);
    }

    /// Run the cleanup now. Later calls do nothing.
    void close()
    {
        if (!runtime)
            return;
        runtime.requireMutation();
        auto rt = runtime;
        auto release = dispose;
        home.remove(this);
        home = null;
        runtime = null;
        dispose = null;
        rt.cleanupNative(release);
    }
}

/// A node of the ownership tree. Closing it cancels its tasks and retires everything that it and
/// its descendants own.
final class Context
{
    private Runtime runtime;
    private Context parent;
    private Links!Context siblings;
    private Owned!Context children;
    private Owned!Task tasks;
    private Owned!Subscription subscriptions;
    private Owned!Source sources;
    private Owned!OwnedResource resources;
    private ReferenceScope values;
    private ObjectScope instances;
    private bool closed, retiring;
    private long id;

    private this(Runtime runtime, Context parent)
    {
        require(runtime.contexts < runtime.maxContexts, Failure.limit, "Context limit");
        this.runtime = runtime;
        this.parent = parent;
        id = identity(runtime.nextContext);
        ++runtime.contexts;
        if (parent)
            parent.children.add(this);
    }

    /// Luau handles that live as long as this context.
    @property ReferenceScope references()
    {
        runtime.vm.check();
        require(alive, Failure.runtime, "Context closed");
        if (!values)
        {
            values = runtime.vm.referenceScope();
        }
        return values;
    }

    /// Host objects that scripts can use as long as this context lives.
    @property ObjectScope objects()
    {
        runtime.requireMutation();
        require(alive, Failure.runtime, "Context closed");
        if (!instances)
            instances = runtime.vm.objectScope();
        return instances;
    }

    /// Run `release` once when this context ends. It cannot enter the VM or the scheduler.
    OwnedResource own(void delegate() release)
    {
        runtime.checkThread();
        require(alive, Failure.runtime, "Context closed");
        return new OwnedResource(runtime, resources, release);
    }

    /// Create a context that ends no later than this one.
    Context child()
    {
        runtime.requireMutation();
        require(alive, Failure.runtime, "Context closed");
        return new Context(runtime, this);
    }

    private bool alive()
    {
        for (auto ctx = this; ctx !is null; ctx = ctx.parent)
            if (ctx.closed || ctx.retiring)
                return false;
        return true;
    }

    /// End this context and its descendants. They refuse new work at once. What they own is
    /// released now or, inside a step or a script call, at the next safe point.
    void close()
    {
        runtime.checkThread();
        if (closed)
            return;
        if (runtime.machine.idle && !runtime.stepping)
        {
            scope (failure)
                runtime.close();
            dispose();
        }
        else if (!retiring)
        {
            retiring = true;
            runtime.cleanup ~= &dispose;
        }
    }

    private void dispose()
    {
        if (closed)
            return;
        // Admission stops for the whole subtree here, because `alive` consults every ancestor.
        retiring = true;
        auto ctx = this;
        while (true)
        {
            if (auto child = ctx.children.newest)
            {
                ctx = child;
                continue;
            }
            auto above = ctx.parent;
            ctx.release();
            if (above)
                above.children.remove(ctx);
            if (ctx is this)
                break;
            ctx = above;
        }
        runtime.maintain();
    }

    /// Retire what this context owns itself, after its children.
    private void release()
    {
        closed = true;
        while (tasks.newest)
            runtime.finish(tasks.newest, TaskStatus.cancelled);
        while (resources.newest)
            resources.newest.close();
        if (instances)
            instances.close();
        while (sources.newest)
            sources.newest.dispose();
        while (auto subscription = subscriptions.newest)
        {
            scope (exit)
                runtime.unsubscribe(subscription);
            if (!runtime.closed)
                subscription.detach.call();
        }
        if (values)
            values.close();
        --runtime.contexts;
    }
}

/// Host view of one managed coroutine. It stays readable after the task ends.
final class Task
{
    private Runtime runtime;

    private void checkThread()
    {
        runtime.machine.threadCheck();
    }

    private bool ended() const
    {
        return state >= TaskStatus.completed;
    }

    private Context context;
    private long id;
    private Function driver;
    private Table cell;
    private TaskStatus state;
    private Wake wake;
    private long waitId;
    private Table waitList;
    private Subscription subscription;
    private Links!Task siblings;
    /// Neighbors among the listeners of a subscription until the task starts, and among the
    /// tasks that join the same one afterwards.
    private Links!Task peers;
    private Task joining;
    private Owned!(Task, "peers") joiners;
    private bool timed, eventQueued, queued, retireOwnerOnFailure;
    private double deadline;
    private ulong sequence;
    private Owned!OwnedResource resources;
    private void delegate(TaskStatus) nothrow terminal;

    /// Run `release` once when this task ends. Only the task that is running can register it.
    OwnedResource own(void delegate() release)
    {
        checkThread();
        require(runtime.current is this && !ended && context.alive
                && !cancelRequested, Failure.runtime, "Inactive task owner");
        return new OwnedResource(runtime, resources, release);
    }

    /// A single owner-thread bookkeeping notification. No VM calls or scheduling.
    void onFinish(void delegate(TaskStatus) nothrow mark)
    {
        checkThread();
        require(!ended && mark && !terminal, Failure.runtime, "Inactive or observed task");
        runtime.requireMutation();
        terminal = mark;
    }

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

    /// A token that can cancel this task from any thread.
    @property Cancellation cancellation()
    {
        checkThread();
        return token;
    }

    private string source;
    private Diagnostic* failure;
    private this()
    {
    }

    /// Current state.
    @property TaskStatus status()
    {
        checkThread();
        return state;
    }

    /// Why the task failed or was cancelled. Empty otherwise.
    @property Diagnostic diagnostic()
    {
        checkThread();
        return failure ? *failure : Diagnostic.init;
    }

    /// Cancel from the owner thread. A task that is running is interrupted and then ends.
    void cancel()
    {
        checkThread();
        if (!ended)
            runtime.cancel(id);
    }
}

/// Bytecode of a library module, compiled once for all threads and runtimes.
private Chunk standardModule(string file, string name)()
{
    import std.concurrency : initOnce;

    __gshared Chunk compiled;
    return initOnce!compiled(compile(import(file), name));
}

/// Start, or continue after a checkpoint. The task receives nothing.
private struct Proceed
{
}

/// The task receives the time it slept on the clock of the host.
private struct Slept
{
    double since;
}

private struct Joined
{
    TaskStatus outcome;
}

private struct WaitFailure
{
    string reason;
}

/// What a resumed task receives. A task waits for one thing at a time.
private alias Wake = SumType!(Proceed, Slept, Joined, WaitFailure, Pending, Table);

/// The scheduling request of `task.spawn`, `task.defer` and `task.delay` in task.luau.
private enum Admission : int
{
    ready,
    deferred,
    delayed
}

private final class Subscription
{
    long id;
    Context owner;
    Function detach;
    Connection connection;
    Links!Subscription siblings;
    /// Admitted listener tasks that have not started.
    Owned!(Task, "peers") jobs;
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

/// A snapshot of the scheduler. Reading it does not depend on the number of tasks.
struct RuntimeStats
{
    VMStats vm;
    /// Live items. `waiters` are tasks inside a signal wait.
    size_t tasks, ready, waitingTasks, timers, contexts, connections, waiters, pendingOperations;
    /// Tasks that ended since the runtime started.
    size_t completed, failed, cancelled;
    /// Completion payload, and triggered listeners and waits, that have not been delivered.
    size_t queuedBytes, peakQueuedBytes, queuedEvents;
    /// Catalog size and cached outcomes.
    size_t modules, loadedModules, failedModules;
    /// Native cleanup that threw.
    size_t cleanupFailures;
}

/// A VM with managed tasks, modules, signals and external completions.
///
/// Every member belongs to the thread that created the runtime, except `Completion`,
/// `Cancellation.request` and `WakeSignal`. Call `close` before releasing it.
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
        catch (Exception failure)
        {
            ++failedCleanup;
            machine.reportNative(failure);
        }
    }

    /// The configured `RuntimeOptions.maxTasks`.
    uint taskLimit()
    {
        checkThread();
        return maxTasks;
    }

    /// Whether `count` more tasks fit now, and one more context if asked. It reserves nothing.
    bool canSchedule(size_t count, bool newContext = false)
    {
        checkThread();
        return !closed && count <= maxTasks - tasks.length && (!newContext || contexts < maxContexts);
    }

    private Modules modules;
    private string delegate(OpaqueUserdata) moduleRequest;

    /// Resolve an application handle to a catalog request. Called before every
    /// cache lookup, so a retired handle cannot retain import authority.
    void resolveModuleHandles(string delegate(OpaqueUserdata) resolve)
    {
        machine.check();
        require(machine.phase == Phase.configuring && !moduleRequest && resolve,
                Failure.configuration, "Invalid module resolver");
        moduleRequest = resolve;
    }

    private Value importModule(Value input)
    {
        string request;
        input.match!((v) {
            static if (is(typeof(v) == ByteString))
            {
                request = cast(string) v.bytes;
                checkText(request);
            }
            else static if (is(typeof(v) == OpaqueUserdata))
            {
                require(moduleRequest !is null, Failure.runtime, "Unsupported module handle");
                request = moduleRequest(v);
            }
            else
                throw new LuauException(Failure.argument, "Expected module request");
        });
        return modules.lookup(request);
    }

    private bool releaseCompileProfile;
    private Context root;
    private uint maxContexts, contexts;
    // Identities are never reused, so an outdated handle cannot reach a later owner.
    private long nextContext, nextWait, nextConnection, nextId;
    // Idempotent retirement in request order. Only already-admitted owners enter
    // and no closure calls user code.
    private void delegate()[] cleanup;

    private void flushCleanup()
    {
        if (!cleanup.length)
            return;
        auto batch = cleanup;
        cleanup = null;
        foreach (dispose; batch)
            dispose();
    }

    // Entry points of the Luau side. See `installLibrary`.
    private Function makeDriver, wrapAsync, makeSignal, connectSource, emitSource, closeSource;
    private Table managedThreads;
    private Subscription[long] subscriptions;
    private Task[long] waiters;
    private uint maxConnections;
    private struct Dispatch
    {
        size_t limit;
        Task[] listeners;
    }

    private Dispatch* dispatch;
    private Mailbox channel;
    private uint maxPending, pending;
    private Task[long] tasks;
    private size_t waitingTasks;

    private size_t completed, failed, cancelled;
    private void delegate(Diagnostic) errorSink;
    private Task[] ready, deferred;
    /// Tasks that remain to be retired after cancellation of the whole VM.
    private long[] doomed;
    private size_t head, liveReady;
    private BinaryHeap!(Timer[], later) timers;
    private Task current;
    private CancellationQueue requests;
    private Cancellation request;
    private uint maxTasks, maxTimers, maxQueuedEvents;
    private uint liveTimers, queuedEvents;
    private bool stepping, closed;
    private ulong sequence;
    private double now = 0;
    private bool sampled;

    /// Create the VM and install `task`, `require` and `@std/signal`.
    this(RuntimeOptions options = RuntimeOptions.init)
    {
        machine = new VM(options.vm);
        errorSink = options.errorSink;
        requests = new CancellationQueue(options.wake);
        machine.cancellation.attach(requests);
        scope (failure)
            machine.shutdown();
        releaseCompileProfile = options.releaseCompileProfile;
        modules = new Modules(machine, options.modules, releaseCompileProfile);
        channel = new Mailbox(options.completionBytes, options.wake);
        maxPending = options.maxPending;
        maxTasks = options.maxTasks;
        maxTimers = options.maxTimers;
        maxQueuedEvents = options.maxQueuedEvents;
        maxContexts = options.maxContexts;
        maxConnections = options.maxConnections;
        timers = heapify!later(cast(Timer[]) null);
        root = new Context(this, null);
        installLibrary();
        machine.claim();
    }

    /// Connect the scheduler to the Luau side of tasks, signals and imports. Those closures
    /// hold every authority that scripts have over the scheduler.
    private void installLibrary()
    {
        Function[] temporary;
        scope (exit)
            foreach (ref fn; temporary)
                fn.release();
        Function keep(Function fn)
        {
            temporary ~= fn;
            return fn;
        }

        Function bind(D)(D handler, bool query = false)
        {
            return keep(machine.bind(handler, query));
        }

        Function factory(Chunk library)
        {
            return keep(keep(machine.loadChunk(library)).call!Function());
        }

        machine.install("require", bind(&importModule, true));
        managedThreads = machine.newTable(true);
        auto tasking = factory(standardModule!("task.luau", "@std/task")).call!(Returns!(Table,
                Function, Function, Function))(bind(&admit), bind(&arm), bind(&cancel),
                keep(machine.taskErrorHandler()), managedThreads,
                bind(&checkpoint), bind(&joinTask));
        auto library = tasking[0];
        scope (exit)
            library.release();
        makeDriver = tasking[1];
        wrapAsync = tasking[2];
        machine.install("task", library);
        void delegate(long) disconnect = &unsubscribe;
        auto signalling = factory(standardModule!("signal.luau", "@std/signal-factory")).call!(
                Returns!(Table, Function, Function,
                Function, Function))(makeDriver, bind(&subscribe), bind(disconnect),
                bind(&admitEvents), keep(tasking[3]), bind(&armSignal),
                bind(&closeWait), bind(&requireMutation));
        auto signals = signalling[0];
        scope (exit)
            signals.release();
        connectSource = signalling[1];
        emitSource = signalling[2];
        closeSource = signalling[3];
        makeSignal = signalling[4];
        machine.registry.includeRuntime();
        modules.addValue("@std/signal", signals,
                analysisHeader ~ "return (nil :: unknown) :: SignalLibrary\n");
    }

    private void checkThread()
    {
        machine.threadCheck();
        require(!machine.cleaning, Failure.runtime, "Scheduler unavailable during cleanup");
    }

    /// The VM, for registration and synchronous calls. The runtime closes it.
    @property VM vm()
    {
        checkThread();
        return machine;
    }

    /// Host maintenance that examines weak values must start between steps and calls.
    void collect()
    {
        machine.requireIdle();
        require(!stepping, Failure.runtime, "Collection requested during step");
        machine.collect();
    }

    /// Current counters.
    @property RuntimeStats stats()
    {
        machine.check();
        auto bytes = channel.usage();
        RuntimeStats result;
        result.vm = machine.stats;
        result.tasks = tasks.length;
        result.ready = liveReady;
        result.waitingTasks = waitingTasks;
        result.timers = liveTimers;
        result.contexts = contexts;
        result.connections = subscriptions.length;
        result.waiters = waiters.length;
        result.pendingOperations = pending;
        result.completed = completed;
        result.failed = failed;
        result.cancelled = cancelled;
        result.queuedBytes = bytes[0];
        result.peakQueuedBytes = bytes[1];
        result.queuedEvents = queuedEvents;
        result.modules = modules.count;
        result.loadedModules = modules.loaded;
        result.failedModules = modules.failed;
        result.cleanupFailures = failedCleanup;
        return result;
    }

    /// Whether a step would do something now. Check it before sleeping on `RuntimeOptions.wake`.
    bool hasImmediateWork()
    {
        machine.check();
        return liveReady || cleanup.length || (tasks.length
                && cancellationPending) || (pending && channel.ready);
    }

    private bool cancellationPending()
    {
        return request || !requests.empty || machine.cancellation.requested;
    }

    /// Fail if this call happens inside `readOnly` or `decide`. Bound functions do it
    /// themselves unless they are marked with `@Query`.
    void requireMutation()
    {
        machine.check();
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
        require(!machine.decisionViolation, Failure.permission, "Rejected decision side effect");
    }

    /// Evaluate a predicate that must have no effect. See `Query`.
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

    /// The task that is running, or null outside a resume.
    Task executingTask()
    {
        machine.check();
        return current;
    }

    /// The context of the task that is running, or null outside a resume.
    Context executionOwner()
    {
        machine.check();
        return current ? current.context : null;
    }

    /// The root of the ownership tree. It ends with the runtime.
    @property Context context()
    {
        checkThread();
        return root;
    }

    private long subscribe(Function detach)
    {
        requireMutation();
        require(subscriptions.length < maxConnections, Failure.limit, "Connection limit");
        require(!modules.initializing, Failure.runtime,
                "Subscriptions unavailable during module initialization");
        auto owner = current ? current.context : root;
        require(owner.alive, Failure.runtime, "Closed subscription owner");
        auto subscription = new Subscription;
        subscription.id = identity(nextConnection);
        subscription.owner = owner;
        subscription.detach = detach.retain();
        subscriptions[subscription.id] = subscription;
        owner.subscriptions.add(subscription);
        return subscription.id;
    }

    private void unsubscribe(long id)
    {
        requireMutation();
        if (auto subscription = id in subscriptions)
            unsubscribe(*subscription);
    }

    private void unsubscribe(Subscription subscription)
    {
        while (subscription.jobs.newest)
            finish(subscription.jobs.newest, TaskStatus.cancelled);
        if (subscription.connection)
            subscription.connection.subscription = null;
        subscription.owner.subscriptions.remove(subscription);
        subscription.detach.release();
        subscriptions.remove(subscription.id);
    }

    /// The current task is about to wait. Its context may already be retiring, and then
    /// the next safe point cancels the wait.
    private void requireSuspendable(string reason)
    {
        requireMutation();
        require(!modules.initializing && current && current.state == TaskStatus.running
                && !current.cancelRequested, Failure.runtime, reason);
    }

    private long armSignal(Table list, Nullable!double timeout)
    {
        requireSuspendable("Invalid signal wait");
        auto id = identity(nextWait);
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
        current.waitId = id;
        waiters[id] = current;
        return id;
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

    private void closeWait(long id)
    {
        if (auto slot = id in waiters)
        {
            auto task = *slot;
            detach(task, false);
            releaseTimer(task);
            task.wake = WaitFailure("Signal closed");
            queue(task);
            maintain();
        }
    }

    private void admitEvents(Function[] jobs, long[] ids, long[] pendingIds, Table payload)
    {
        requireMutation();
        require(!modules.initializing && jobs.length == ids.length,
                Failure.runtime, "Invalid signal admission");
        require(!dispatch || jobs.length <= dispatch.limit, Failure.limit, "Listener batch limit");
        require(jobs.length <= maxTasks - tasks.length, Failure.limit, "Signal queue limit");
        require(jobs.length <= maxQueuedEvents - queuedEvents
                && pendingIds.length <= maxQueuedEvents - queuedEvents - jobs.length,
                Failure.limit, "Queued event limit");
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
            auto subscription = subscriptions.get(ids[i], null);
            require(subscription && subscription.owner.alive, Failure.runtime,
                    "Closed subscription");
            auto task = enqueue(driver, Table.init, subscription.owner);
            task.subscription = subscription;
            subscription.jobs.add(task);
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
            t.wake = retained[i];
            retained[i] = Table.init;
            queue(t);
        }
        if (dispatch)
            dispatch.listeners = batch;
        if (waiting.length)
            maintain();
    }

    /// Create an event source that ends with `owner`, or with the runtime. A collectible observer
    /// lets `Signal.abandoned` report when no script can listen anymore.
    Signal!Args newSignal(Args...)(Context owner = null, bool collectibleObserver = false)
    {
        requireMutation();
        if (!owner)
            owner = root;
        require(owner.runtime is this && owner.alive, Failure.runtime, "Invalid signal owner");
        auto source = new Signal!Args(owner,
                makeSignal.call!Table(collectibleObserver), collectibleObserver);
        owner.sources.add(source);
        return source;
    }

    /// A workspace for editors and analyzers, by path. It contains the source of the whole catalog,
    /// so treat it as private.
    string[string] analysisFiles(string identity = "@host")
    {
        machine.check();
        return modules.analysisFiles(identity);
    }

    /// Add every source of a project below `@project`.
    void addProject(Project project)
    {
        machine.check();
        project.each((id, source) { addModule(id, source); });
    }

    /// Publish hand-written bindings as `@native/name`.
    void registerModule(string id, ManualBinding[] bindings)
    {
        import std.algorithm : startsWith;

        machine.check();
        require(machine.phase == Phase.configuring && id.startsWith("@native/"),
                Failure.runtime, "Invalid native module");
        scope (failure)
            close();
        Declaration[] members;
        auto table = machine.manualTable(bindings, members);
        scope (exit)
            table.release();
        machine.registry.addModule(id, members);
        modules.addValue(id, table);
    }

    /// Publish the `@Expose` members of a D module as `@native/name`.
    void registerModule(alias api)(string id)
    {
        import std.algorithm : startsWith;

        require(machine.phase == Phase.configuring && id.startsWith("@native/"),
                Failure.runtime, "Invalid native module");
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

    /// Add one source under its canonical name, such as `@project/name.luau`.
    void addModule(string id, string source)
    {
        modules.add(id, source);
    }

    /// Add a module that was compiled earlier with the profile of this runtime.
    void addModule(Chunk artifact)
    {
        modules.add(artifact);
    }

    /// Let scripts write `@name/path` for modules below `root`.
    void addAlias(string name, string root)
    {
        modules.addAlias(name, root);
    }

    /// Bind a function whose first parameter is a `Completion`. The script waits for the
    /// result while other tasks run. The remaining parameters are passed by copy.
    void registerAsync(alias fn)(string name = publicName!fn)
    {
        machine.check();
        require(machine.phase == Phase.configuring, Failure.configuration,
                "Async configuration sealed");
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
            requireSuspendable("Async admission requires a running task");
            require(pending < maxPending, Failure.limit, "Pending operation limit");
            auto token = new Completion!R(channel, current.id);
            setStatus(current, TaskStatus.waiting);
            Pending operation = new Delivery!R(token);
            current.wake = operation;
            pending++;
            scope (failure)
            {
                operation.discard();
                current.wake = Proceed();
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

    /// Compile an entry script and queue it under `owner`, or under the root context.
    Task start(string source, string name, Context owner = null)
    {
        machine.check();
        machine.requireIdle();
        require(!stepping, Failure.runtime, "Cannot start during a step");
        if (!owner)
            owner = root;
        require(owner.runtime is this && owner.alive, Failure.runtime, "Invalid task owner");
        auto fn = machine.load(compile(source, name,
                CompileOptions(releaseCompileProfile, machine.sourceByteLimit)));
        scope (exit)
            fn.release();
        auto driver = makeDriver.call!Function(fn);
        scope (exit)
            driver.release();
        auto entry = enqueue(driver, Table.init, owner);
        entry.source = name;
        return entry;
    }

    /// Queue an existing function under an explicit owner without running it on the calling stack.
    Task schedule(Args...)(Context owner, Function fn, Args args)
    {
        requireMutation();
        require(owner && owner.runtime is this && owner.alive && !modules.initializing
                && (!current || (current.context.alive && !current.cancelRequested)),
                Failure.runtime, "Invalid scheduling owner");
        machine.seal();
        auto driver = makeDriver.call!Function(fn, args);
        scope (exit)
            driver.release();
        return enqueue(driver, Table.init, owner);
    }

    private Task enqueue(Function driver, Table cell, Context owner,
            Admission mode = Admission.ready, double delay = 0)
    {
        require(tasks.length < maxTasks, Failure.limit, "Task limit");
        auto deadline = wakeTime(delay);
        auto task = new Task;
        task.id = identity(nextId);
        task.runtime = this;
        if (current)
            task.source = current.source;
        task.token = new Cancellation(requests, task.id);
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
        if (mode == Admission.delayed)
            reserveTimer(task);
        scope (failure)
            releaseTimer(task);
        tasks[task.id] = task;
        owner.tasks.add(task);
        scope (failure)
        {
            owner.tasks.remove(task);
            tasks.remove(task.id);
        }
        final switch (mode)
        {
        case Admission.ready:
            queue(task);
            break;
        case Admission.deferred:
            queue(task, true);
            break;
        case Admission.delayed:
            timers.insert(Timer(task.deadline, task.sequence, task));
            break;
        }
        return task;
    }

    private long admit(Function driver, Table cell, int mode, double delay)
    {
        requireMutation();
        require(!modules.initializing && current !is null && current.context.alive
                && !current.cancelRequested, Failure.runtime,
                "Task admission requires a running task");
        return enqueue(driver, cell, current.context, cast(Admission) mode, delay).id;
    }

    private double wakeTime(double delay)
    {
        require(isFinite(delay) && delay >= 0 && isFinite(now + delay),
                Failure.argument, "Invalid duration");
        return now + delay;
    }

    private ulong nextSequence()
    {
        require(sequence < ulong.max, Failure.limit, "Timer sequence exhausted");
        return ++sequence;
    }

    private void reserveTimer(Task task)
    {
        require(liveTimers < maxTimers, Failure.limit, "Timer limit");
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
            task.subscription.jobs.remove(task);
            task.subscription = null;
        }
        if (task.eventQueued)
        {
            task.eventQueued = false;
            --queuedEvents;
        }
    }

    private void joinTask(long id)
    {
        requireSuspendable("Join requires a running task");
        auto entry = id in tasks;
        require(entry !is null, Failure.runtime, "Invalid task handle");
        for (auto ancestor = *entry; ancestor; ancestor = ancestor.joining)
            require(ancestor !is current, Failure.runtime, "Cyclic task join");
        setStatus(current, TaskStatus.waiting);
        current.joining = *entry;
        (*entry).joiners.add(current);
    }

    private void checkpoint()
    {
        requireSuspendable("Invalid checkpoint");
        setStatus(current, TaskStatus.waiting);
        queue(current, true);
    }

    private void arm(double delay)
    {
        requireSuspendable("Invalid wait");
        current.deadline = wakeTime(delay);
        current.sequence = nextSequence();
        reserveTimer(current);
        scope (failure)
            releaseTimer(current);
        setStatus(current, TaskStatus.waiting);
        current.wake = Slept(now);
    }

    private void setStatus(Task task, TaskStatus state)
    {
        import std.conv : to;

        if (task.cell != Table.init)
            task.cell.set("status", state.to!string);
        transition(task, state);
    }

    private void transition(Task task, TaskStatus state)
    {
        waitingTasks += (state == TaskStatus.waiting) - (task.state == TaskStatus.waiting);
        task.state = state;
    }

    private void finish(Task task, TaskStatus status)
    {
        if (status == TaskStatus.cancelled)
        {
            auto message = machine.cancellation.requested
                ? "VM execution cancelled" : "Task cancelled";
            task.failure = new Diagnostic(Failure.cancelled, message,
                    task.source, task.failure ? task.failure.trace : null, task.id, task.context.id);
        }
        scope (exit)
        {
            task.token.retire();
            transition(task, status);
            while (task.resources.newest)
                task.resources.newest.close();
            unqueue(task);
            releaseTimer(task);
            releaseEvent(task);
            task.wake.match!((Table payload) { payload.release(); }, (Pending operation) {
                operation.discard();
                pending--;
            }, (_) {});
            task.wake = Proceed();
            task.context.tasks.remove(task);
            tasks.remove(task.id);
            if (task.joining)
            {
                task.joining.joiners.remove(task);
                task.joining = null;
            }
            task.joiners.drain((Task waiter) {
                waiter.joining = null;
                if (!closed && waiter.context.alive)
                {
                    waiter.wake = Joined(status);
                    queue(waiter, true);
                }
            });
            task.driver.release();
            task.driver = Function.init;
            task.cell.release();
            task.cell = Table.init;
            if (status == TaskStatus.failed && task.retireOwnerOnFailure)
                task.context.close();
            task.context = null;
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

    private void cancel(long id)
    {
        requireMutation();
        if (auto entry = id in tasks)
        {
            auto task = *entry;
            task.token.mark();
            if (task !is current)
            {
                finish(task, TaskStatus.cancelled);
                maintain();
            }
        }
    }

    /// Run the driver until its next wait and report whether it ended.
    private bool resume(Task task, Duration limit)
    {
        auto wake = task.wake;
        task.wake = Proceed();
        machine.taskCancellation(task.token);
        // Only the script pays for a tight limit. Retirement of its owner
        // runs under the VM limit, because a failure there is fatal.
        machine.restrictExecution(limit);
        scope (exit)
        {
            machine.restrictExecution();
            machine.taskCancellation(null);
        }
        return wake.match!(reason => deliver(task, reason));
    }

    private bool deliver(Task task, Proceed)
    {
        return task.driver.call!bool();
    }

    private bool deliver(Task task, Slept sleep)
    {
        return task.driver.call!bool(now - sleep.since);
    }

    private bool deliver(Task task, Joined join)
    {
        import std.conv : to;

        return task.driver.call!bool(join.outcome.to!string);
    }

    private bool deliver(Task task, WaitFailure failure)
    {
        return task.driver.call!bool(false, failure.reason);
    }

    private bool deliver(Task task, Pending operation)
    {
        pending--;
        return operation.resume(task.driver);
    }

    private bool deliver(Task task, Table payload)
    {
        scope (exit)
            payload.release();
        return task.driver.call!bool(true, payload);
    }

    /// The next cancellation request.
    private Cancellation takeRequest()
    {
        if (!request)
            request = requests.take();
        auto next = request;
        if (next)
            request = CancellationQueue.advance(next);
        return next;
    }

    /// Retire cancelled tasks until `end`. What remains is found by the next step.
    private void retireCancelled(MonoTime end)
    {
        void retire(long id)
        {
            if (auto task = id in tasks)
            {
                finish(*task, TaskStatus.cancelled);
                maintain();
            }
        }

        if (machine.cancellation.requested && !doomed.length)
            doomed = tasks.keys.sort!"a > b".release;
        while (doomed.length && MonoTime.currTime < end)
        {
            immutable id = doomed[0];
            doomed = doomed[1 .. $];
            retire(id);
        }
        while (auto token = takeRequest())
        {
            retire(token.task);
            if (MonoTime.currTime >= end)
                break;
        }
    }

    /// Queue the tasks of finished operations until `end` and report whether all were read.
    private bool receive(MonoTime end)
    {
        while (MonoTime.currTime < end)
        {
            immutable id = channel.pop();
            if (!id)
                return true;
            if (auto task = id in tasks)
                queue(*task);
        }
        return !channel.ready;
    }

    /// Queue the tasks of due timers until `end`.
    private void promote(MonoTime end)
    {
        while (!timers.empty && MonoTime.currTime < end)
        {
            auto timer = timers.front;
            if (timer.live && timer.deadline > now)
                break;
            timers.removeFront();
            if (!timer.live)
                continue;
            auto task = timer.task;
            releaseTimer(task);
            if (task.waitId)
            {
                detach(task);
                task.wake = WaitFailure("Signal wait timed out");
            }
            queue(task);
        }
    }

    private bool timerDue()
    {
        return !timers.empty && timers.front.deadline <= now;
    }

    private void queue(Task task, bool delayed = false)
    {
        require(!task.queued, Failure.runtime, "Duplicate task admission");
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

    /// Step with the default time budget.
    StepResult step(double time, uint resumes)
    {
        return step(time, StepBudget(resumes));
    }

    /// Deliver cancellations, completions and due timers, then resume tasks in order.
    ///
    /// `time` is in seconds on a clock of the host that never goes back. Timers and `task.wait` use
    /// it. The budgets use the real clock.
    StepResult step(double time, StepBudget budget)
    {
        // An empty step needs no clock.
        auto start = tasks.length || cleanup.length ? MonoTime.currTime : MonoTime.init;
        require(budget.elapsed > Duration.zero && budget.elapsed <= int.max.msecs
                && budget.perResume > Duration.zero, Failure.argument, "Invalid step duration");
        auto end = start + budget.elapsed;
        machine.check();
        machine.requireIdle();
        require(!stepping && isFinite(time) && (!sampled || time >= now),
                Failure.runtime, "Invalid scheduler step");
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
            doomed = null;
            ready = deferred = null;
            head = 0;
            // Every remaining request names a task that has already finished.
            while (takeRequest())
            {
            }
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
            stepping = false;
        maintain();
        // Each source of eligible work gets a share of the time and the resumes keep the last
        // one. A scan that does not finish stays owned by the runtime.
        bool unread;
        if (budget.resumes)
        {
            immutable quarter = budget.elapsed / 4;
            retireCancelled(start + quarter);
            unread = !receive(start + 2 * quarter);
            promote(end - quarter);
            if (MonoTime.currTime < end)
            {
                ready ~= deferred;
                deferred = null;
            }
        }
        immutable unfinished = unread || request || doomed.length || timerDue;
        StepResult result;
        while (head < ready.length && result.resumed < budget.resumes && MonoTime.currTime < end)
        {
            auto task = dequeue();
            if (task.id !in tasks)
                continue;
            if (!task.context.alive || task.cancelRequested || machine.cancellation.requested)
            {
                finish(task, TaskStatus.cancelled);
                continue;
            }
            result.resumed++;
            run(task, budget.perResume);
            flushCleanup();
        }
        ready = head == ready.length ? null : ready[head .. $];
        head = 0;
        flushCleanup();
        while (!timers.empty && !timers.front.live)
            timers.removeFront();
        if (!timers.empty)
            result.nextWake = timers.front.deadline;
        result.ready = liveReady;
        result.pending = tasks.length;
        result.pendingExternal = pending != 0;
        immutable stopped = result.resumed == budget.resumes || MonoTime.currTime >= end;
        result.budgetExhausted = unfinished || (stopped && (hasImmediateWork || timerDue));
        return result;
    }

    private Task dequeue()
    {
        auto task = ready[head];
        ready[head++] = null;
        if (head >= 64 && head >= ready.length / 2)
        {
            ready = ready[head .. $];
            head = 0;
        }
        return task;
    }

    /// Resume one task and settle what it did.
    private void run(Task task, Duration limit)
    {
        current = task;
        scope (exit)
            current = null;
        unqueue(task);
        releaseEvent(task);
        immutable contextId = task.context.id;
        try
        {
            setStatus(task, TaskStatus.running);
            immutable ended = resume(task, limit);
            if (task.cancelRequested)
                finish(task, TaskStatus.cancelled);
            else if (ended)
                finish(task, TaskStatus.completed);
            else
            {
                require(task.state == TaskStatus.waiting, Failure.runtime,
                        "Unrecognized task wait");
                if (task.timed)
                    timers.insert(Timer(task.deadline, task.sequence, task));
            }
        }
        catch (LuauException ex)
        {
            auto cause = ex.diagnostic;
            task.failure = new Diagnostic(cause.kind, ex.msg,
                    cause.source.length ? cause.source : task.source,
                    cause.trace, task.id, contextId);
            if (task.id !in tasks)
                return;
            if (task.cancelRequested || machine.cancellation.requested)
            {
                finish(task, TaskStatus.cancelled);
                return;
            }
            finish(task, TaskStatus.failed);
            if (!errorSink)
                return;
            try
                errorSink(*task.failure);
            catch (Exception)
            { /* A host observer cannot abort scheduler cleanup. */ }
        }
    }

    /// Cancel every task, retire every owner and close the VM. Later calls do nothing.
    void close()
    {
        checkThread();
        if (closed)
            return;
        machine.requireIdle();
        require(!stepping, Failure.runtime, "Cannot close during scheduler step");
        closed = true;
        scope (exit)
            machine.shutdown();
        channel.detach();
        errorSink = null;
        moduleRequest = null;
        modules.close();
        root.dispose();
        timers = heapify!later(cast(Timer[]) null);
        cleanup = null;
        doomed = null;
        ready = deferred = null;
    }
}

/// One D listener of a `Signal`.
final class Connection
{
    private Subscription subscription;
    private bool closing;

    /// False after a disconnect, or once the signal or its context has ended.
    bool connected()
    {
        if (!subscription)
            return false;
        subscription.owner.runtime.checkThread();
        return true;
    }

    /// Stop listening and cancel deliveries that have not started. Inside a script call it takes
    /// effect at the next safe point.
    void disconnect()
    {
        if (!connected)
            return;
        auto runtime = subscription.owner.runtime;
        if (runtime.machine.idle)
            dispose();
        else if (!closing)
        {
            closing = true;
            runtime.cleanup ~= &dispose;
        }
    }

    private void dispose()
    {
        if (!subscription)
            return;
        subscription.detach.call();
        subscription.owner.runtime.unsubscribe(subscription);
    }
}

/// The part of a signal that its owner retires without knowing the payload.
private abstract class Source
{
    private Context context;
    private Links!Source siblings;
    private bool closing;

    protected abstract void dispose();
}

/// An event source that belongs to the host. Scripts receive only its observer.
@EventBinding final class Signal(Args...) : Source
{
    /// Types that `emit` delivers.
    alias Payload = Args;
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
        require(context !is null && !closing, Failure.invalidReference, "Signal closed");
        context.runtime.machine.check();
        return context.runtime;
    }

    /// Call `listener` in a task of its own for each event.
    Connection connect(void delegate(Args) listener)
    {
        auto rt = owner;
        require(listener !is null, Failure.runtime, "Empty listener");
        auto callback = rt.machine.bind(listener);
        scope (exit)
            callback.release();
        // This private factory synchronously admits exactly one subscription.
        rt.connectSource.call(source, callback);
        auto subscription = rt.subscriptions[rt.nextConnection];
        subscription.owner.subscriptions.remove(subscription);
        subscription.owner = context;
        context.subscriptions.add(subscription);
        auto connection = new Connection;
        connection.subscription = subscription;
        subscription.connection = connection;
        return connection;
    }

    /// The script side: `connect`, `once` and `wait`. The caller releases the handle.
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

    /// Queue every listener and wake every waiter, or fail without starting any.
    void emit(Args args)
    {
        owner.emitSource.call(source, args);
    }

    /// Admit the entire listener batch or fail before scheduling any listener.
    /// Existing waiters already own their tasks. Only newly created jobs are returned.
    Task[] emitBounded(size_t limit, Args args)
    {
        auto rt = owner;
        require(!rt.dispatch, Failure.runtime, "Nested event admission");
        auto batch = Runtime.Dispatch(limit);
        rt.dispatch = &batch;
        scope (exit)
            rt.dispatch = null;
        rt.emitSource.call(source, args);
        return batch.listeners;
    }

    /// Disconnect every listener and fail every wait. Inside a script call it takes effect at the
    /// next safe point.
    void close()
    {
        if (!context)
            return;
        auto rt = context.runtime;
        if (rt.machine.idle)
            dispose();
        else if (!closing)
        {
            closing = true;
            rt.cleanup ~= &dispose;
        }
    }

    protected override void dispose()
    {
        if (!context)
            return;
        auto rt = context.runtime;
        rt.checkThread();
        if (!rt.closed)
            rt.closeSource.call(source);
        source.release();
        source = Table.init;
        context.sources.remove(this);
        context = null;
    }
}

// Keep library tests separate from consumer test builds.
version (MeykolauTests)  : @ScriptClass(Ownership.hostOwned) private class Probe
{
    @Expose int value = 7;
}

unittest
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
    enforce(root.status == TaskStatus.waiting, root.diagnostic.message);
    enforce(first.resumed == 2 && first.nextWake.get == 11);
    rt.step(10.5, 10);
    rt.step(11, 10);
    enforce(root.status == TaskStatus.completed, root.diagnostic.message);
    auto invalid = rt.start("coroutine.yield()", "yield");
    rt.step(12, 2);
    enforce(invalid.status == TaskStatus.failed);
    auto sleeper = rt.start("task.wait(100)", "sleeper", ctx);
    rt.step(12, 2);
    ctx.close();
    enforce(sleeper.status == TaskStatus.cancelled && rt.step(12, 1).pending == 0);
    assertThrown!LuauException(rt.step(11, 1));
}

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
    enforce(delayedToken !is null, task.diagnostic.message);
    rt.close();
    enforce(!delayedToken.succeed(0) && delayedToken.cancelled);
    delayedToken = null;
}

unittest
{
    import std.exception : enforce;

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
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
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
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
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
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
}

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
    enforce(count == 7 && task.status == TaskStatus.completed, task.diagnostic.message);
    connection.disconnect();
    enforce(!connection.connected);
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
    enforce(task.status == TaskStatus.completed && attempts == 1, task.diagnostic.message);
}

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
    enforce(rt.step(2, 2).pending == 0 && task.status == TaskStatus.completed,
            task.diagnostic.message);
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
        enforce(rt.step(1, 16).pending == 0
                && entry.status == TaskStatus.completed, entry.diagnostic.message);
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
    enforce(overflow.status == TaskStatus.completed, overflow.diagnostic.message);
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
            && rt.stats.waiters == 0 && rt.stats.failed == 0, task.diagnostic.message);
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
            && !rt.stats.timers, task.diagnostic.message);
}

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
        auto target = rt.vm.stats.growthAttempts + ordinal;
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
            enforce(rt.vm.stats.growthAttempts >= target, ex.msg);
        }
        auto hit = rt.vm.stats.growthAttempts >= target;
        rt.vm.failGrowth(0);
        enforce(!rt.modules.initializing);
        if (!hit)
        {
            enforce(task.status == TaskStatus.completed, task.diagnostic.message);
            enforce(rt.stats.connections == 0 && rt.stats.queuedBytes == 0);
            finished = true;
        }
        ctx.close();
        enforce(rt.stats.tasks == 0 && rt.stats.pendingOperations == 0
                && rt.stats.waiters == 0 && rt.stats.connections == 0 && rt.stats.queuedEvents == 0);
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
    enforce(task.status == TaskStatus.completed && !rt.stats.waiters, task.diagnostic.message);
    auto cancelled = rt.start(q{
        local me
        me = task.spawn(function() task.cancel(me); task.wait(0) end)
        task.wait()
        assert(me.status == "cancelled")
        task.cancel(me)
    }, "self");
    rt.step(3, 8);
    rt.step(4, 8);
    enforce(cancelled.status == TaskStatus.completed, cancelled.diagnostic.message);
}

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
                && task.diagnostic.kind == kinds[i], task.diagnostic.message);
        enforce(task.diagnostic.source == "@project/problem.luau" && task.diagnostic.taskId > 0);
        enforce(task.diagnostic.trace.canFind("@project/problem.luau:1")
                && task.diagnostic.line == 1 && task.diagnostic.contextId > 0,
                task.diagnostic.trace);
        enforce(!task.diagnostic.message.canFind("/private/"));
        ctx.close();
        enforce(!rt.stats.connections && !rt.stats.pendingOperations);
    }
    assertThrown!LuauException(rt.registerAsync!hold("late"));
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

unittest
{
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
                : TaskStatus.completed), task.diagnostic.message);
        enforce(!sink.succeed("duplicate") && !rt.stats.pendingOperations && !rt.stats.queuedBytes);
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
        enforce(task.status == TaskStatus.failed && task.diagnostic.kind == Failure.moduleLoad);
        enforce(task.diagnostic.source == "@project/broken.luau"
                && task.diagnostic.line == 2, task.diagnostic.trace);
        enforce(rt.stats.failedModules == 1);
    }
}

unittest
{
    import std.exception : enforce;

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
    enforce(job.status == TaskStatus.completed, job.diagnostic.message);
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
    // The time ran out during the last task, and nothing was left behind.
    rt.start("work()", "alone");
    auto alone = rt.step(0, StepBudget(8, 15.msecs));
    enforce(alone.resumed == 1 && !alone.pending && !alone.budgetExhausted);
    auto ctx = rt.context.child();
    auto signal = rt.newSignal!int(ctx);
    auto conn = signal.connect((int x) { ctx.close(); });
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
    enforce(job.status == TaskStatus.completed, job.diagnostic.message);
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
    enforce(waiter.status == TaskStatus.completed && received == 42, waiter.diagnostic.message);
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
    enforce(task.status == TaskStatus.completed && rt.stats.failedModules == 1,
            task.diagnostic.message);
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
            && caller.diagnostic.kind == Failure.cancelled && third.status == TaskStatus.completed);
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
            && task.diagnostic.message.canFind("Subscriptions unavailable during module initialization"),
            task.diagnostic.message);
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
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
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
    parent.close();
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
    scope (exit)
        rt.close();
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
    scope (exit)
        rt.close();
    rt.addModule("@project/example.luau", "return {}");
    bool valid = true;
    rt.resolveModuleHandles((handle) {
        require(valid, Failure.runtime, "Retired module");
        return "@project/example";
    });
    rt.vm.register!ModuleToken();
    auto token = new ModuleToken;
    rt.vm.setGlobal("token", token);
    enforce(rt.vm.execute!bool("return require(token) == require('@project/example')", "alias"));
    valid = false;
    enforce(rt.vm.execute!bool("return not pcall(require,token)", "revoked"));
}

@ScriptClass(Ownership.scriptOwned) private final class ModuleToken
{
}

// Teardown runs in one documented order, from the newest value to the oldest.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    string[] order;
    void delegate() note(string name)
    {
        return () { order ~= name; };
    }

    auto parent = rt.context.child();
    parent.own(note("parent 1"));
    auto middle = parent.own(note("parent 2"));
    parent.own(note("parent 3"));
    foreach (i; 0 .. 40)
    {
        import std.conv : to;

        auto child = parent.child();
        child.own(note("child " ~ i.to!string ~ " a"));
        child.own(note("child " ~ i.to!string ~ " b"));
    }
    middle.close();
    middle.close();
    enforce(order == ["parent 2"]);
    parent.close();
    enforce(order.length == 83 && order[1 .. 5] == [
        "child 39 b", "child 39 a", "child 38 b", "child 38 a"
    ]);
    enforce(order[$ - 2 .. $] == ["parent 3", "parent 1"]);
}

// Cancellation reaches only its own task, from any thread, without a scan.
unittest
{
    import core.thread : Thread;
    import std.exception : enforce;

    RuntimeOptions options;
    options.wake = new WakeSignal;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    Task[] sleepers;
    foreach (_; 0 .. 200)
        sleepers ~= rt.start("task.wait(1000)", "sleeper");
    rt.step(0, 1000);
    enforce(rt.stats.waitingTasks == 200 && !rt.hasImmediateWork);
    sleepers[0].cancel();
    enforce(sleepers[0].status == TaskStatus.cancelled && !rt.hasImmediateWork
            && !options.wake.wait(0.msecs));
    auto tokens = [
        sleepers[0].cancellation, sleepers[7].cancellation,
        sleepers[9].cancellation, sleepers[7].cancellation
    ];
    Thread[] workers;
    foreach (token; tokens)
        workers ~= (Cancellation token) { return new Thread({ token.request(); }); }(token);
    foreach (worker; workers)
        worker.start();
    foreach (worker; workers)
        worker.join();
    enforce(options.wake.wait(2000.msecs) && rt.hasImmediateWork);
    // The owner can retire a task before the queued request is read.
    sleepers[9].cancel();
    rt.step(1, 1000);
    enforce(!rt.hasImmediateWork && rt.stats.cancelled == 3 && rt.stats.waitingTasks == 197);
    enforce(sleepers[7].status == TaskStatus.cancelled && sleepers[8].status == TaskStatus.waiting);
    // A request that comes after the end does not rewrite the outcome.
    auto brief = rt.start("", "brief");
    rt.step(1, 1000);
    brief.cancellation.request();
    enforce(brief.status == TaskStatus.completed && !brief.cancellation.requested);
    // Requests left behind by finished tasks do not keep an empty runtime awake.
    auto last = sleepers[8].cancellation;
    cancelOwned(rt.context);
    last.request();
    enforce(!rt.hasImmediateWork && !rt.step(2, 10).budgetExhausted);
}

private void cancelOwned(Context context)
{
    while (context.tasks.newest)
        context.tasks.newest.cancel();
}

unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.vm.registerDelegate("pause", delegate void() {
        import core.thread : Thread;

        Thread.sleep(10.msecs);
    });
    auto endless = rt.start("while true do end", "endless");
    auto next = rt.start("local n = 0 for i = 1, 100 do n += i end assert(n == 5050)", "next");
    immutable start = MonoTime.currTime;
    rt.step(0, StepBudget(8, 500.msecs, 5.msecs));
    enforce(MonoTime.currTime - start < 400.msecs);
    enforce(endless.status == TaskStatus.failed && endless.diagnostic.kind == Failure.timeout);
    enforce(next.status == TaskStatus.completed, next.diagnostic.message);
    // The tighter limit belongs to that step alone.
    enforce(rt.vm.execute!int("pause() for i = 1, 100 do end return 1", "host") == 1);
    // A limit that no script can meet fails the task and spares the runtime.
    auto owner = rt.context.child();
    auto signal = rt.newSignal!int(owner);
    signal.connect((int) {});
    auto hopeless = rt.start("task.wait()", "hopeless", owner);
    hopeless.closeOwnerOnFailure();
    rt.step(1, StepBudget(8, 500.msecs, 1.hnsecs));
    enforce(hopeless.status == TaskStatus.failed && !rt.stats.connections);
    enforce(rt.vm.execute!int("return 1", "alive") == 1);
}

// Every identity crosses 32 bits together, as in a process that never restarts.
unittest
{
    import std.exception : enforce;

    RuntimeOptions options;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    rt.registerAsync!(worker)("work");
    rt.nextId = rt.nextContext = rt.nextWait = rt.nextConnection = uint.max;
    auto owner = rt.context.child();
    auto signal = rt.newSignal!int(owner);
    int received;
    auto connection = signal.connect((int value) { received += value; });
    rt.vm.setGlobal("limit", 3);
    auto main = rt.start(q{
        local child = task.spawn(function() task.wait(1) end)
        local doomed = task.delay(50, function() error("ran") end)
        task.cancel(doomed)
        assert(task.join(child) == "completed" and doomed.status == "cancelled")
        assert(work(limit) == 4)
    }, "wide", owner);
    signal.emit(5);
    foreach (time; 0 .. 2000)
    {
        rt.step(time, 100);
        if (main.status == TaskStatus.completed || main.status == TaskStatus.failed)
            break;
        import core.thread : Thread;

        Thread.sleep(1.msecs);
    }
    enforce(main.status == TaskStatus.completed, main.diagnostic.message);
    enforce(received == 5 && main.id > uint.max && owner.id > uint.max
            && connection.subscription.id > uint.max);
    owner.close();
    enforce(!rt.stats.tasks && !rt.stats.connections);
}

unittest
{
    import std.exception : enforce;

    RuntimeOptions options;
    string[] causes;
    options.vm.nativeErrorSink = (failure) { causes ~= failure.msg; };
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    auto owner = rt.context.child();
    owner.own(() { throw new Exception("disk full"); });
    owner.close();
    enforce(causes == ["disk full"] && rt.stats.cleanupFailures == 1);
}

// Every failure names its source and line, wherever the entry or one of its modules breaks.
unittest
{
    import std.exception : collectException, enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.addModule("@project/broken.luau", "local a = 1\nlocal b = = 2");
    auto direct = collectException!LuauException(rt.start("\nlocal = 1", "@project/entry.luau"));
    enforce(direct.diagnostic.source == "@project/entry.luau" && direct.diagnostic.line == 2);
    enforce(direct.msg.length > 23 && direct.msg[0 .. 23] == "@project/entry.luau:2: ", direct.msg);
    auto importer = rt.start("return require('./broken')", "@project/importer.luau");
    auto thrower = rt.start("\n\nerror({ code = 1 })", "@project/thrower.luau");
    rt.step(0, 8);
    enforce(importer.diagnostic.kind == Failure.moduleLoad && importer.diagnostic.line == 2
            && importer.diagnostic.source == "@project/broken.luau", importer.diagnostic.message);
    enforce(thrower.diagnostic.message == "Raised a value of type table"
            && thrower.diagnostic.line == 3);
}

// A context owns lifetimes and is no security boundary. All contexts of one VM share its modules,
// and a function acts for the task that calls it, not for the context that created it.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.vm.register!Probe();
    rt.addModule("@project/shared.luau", "return {}");
    auto giver = rt.context.child(), taker = rt.context.child();
    auto probe = giver.objects.adopt(new Probe);
    rt.vm.setGlobal("probe", probe);
    rt.start(q{
        local shared = require("@project/shared")
        function shared.act()
            task.spawn(function() task.wait(100) end)
            require("@std/signal").new().event:connect(function() end)
            return pcall(function() return probe.value end)
        end
        assert(shared.act())
    }, "@project/giver.luau", giver);
    rt.step(0, 8);
    enforce(giver.tasks.length == 1 && giver.subscriptions.length == 1);
    giver.close();
    auto task = rt.start(q{
        local shared = require("@project/shared")
        assert(not shared.act())
    }, "@project/taker.luau", taker);
    rt.step(1, 8);
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
    enforce(taker.tasks.length == 1 && taker.subscriptions.length == 1);
    taker.close();
    enforce(rt.stats.tasks == 0 && rt.stats.connections == 0);
}

// Waiters of one task resume in the order in which they joined it.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    string order;
    rt.vm.registerDelegate("note", (string name) { order ~= name; });
    auto main = rt.start(q{
        local goal = task.delay(5, function() end)
        local joiners = {}
        for i = 1, 5 do
            joiners[i] = task.spawn(function() note(tostring(i) .. task.join(goal)) end)
        end
        task.wait(1)
        for _, i in { 1, 3, 5 } do task.cancel(joiners[i]) end
        task.wait(1)
        task.spawn(function() note("6" .. task.join(goal)) end)
        task.wait(1)
        task.cancel(goal)
    }, "@project/join.luau");
    foreach (time; 0 .. 5)
        rt.step(time, 32);
    enforce(main.status == TaskStatus.completed, main.diagnostic.message);
    enforce(order == "2cancelled4cancelled6cancelled" && rt.stats.tasks == 0, order);
}

// Random lifecycles against invariants that must hold between any two operations.
unittest
{
    import std.algorithm : count;
    import std.exception : enforce;
    import std.random : Random, uniform;

    foreach (seed; 0 .. 40)
    {
        auto random = Random(seed);
        auto rt = new Runtime;
        scope (exit)
            rt.close();
        Context[] contexts = [rt.context.child()];
        Signal!int[] signals;
        Connection[] connections;
        Task[] started;
        int opened, disposed;
        double time = 0;
        T pick(T)(T[] values)
        {
            return values[uniform(0, values.length, random)];
        }

        foreach (operation; 0 .. 150)
        {
            auto context = pick(contexts);
            immutable usable = context.alive;
            final switch (uniform(0, 10, random))
            {
            case 0:
                if (usable)
                    contexts ~= context.child();
                break;
            case 1:
                if (usable)
                    started ~= rt.start("task.wait(3) task.spawn(function() task.wait(2) end)",
                            "a", context);
                break;
            case 2:
                if (usable)
                    started ~= rt.start("local t = task.delay(4, function() end) task.join(t)",
                            "b", context);
                break;
            case 3:
                if (usable)
                {
                    context.own(() { ++disposed; });
                    ++opened;
                }
                break;
            case 4:
                if (usable)
                    signals ~= rt.newSignal!int(context);
                break;
            case 5:
                if (signals.length && pick(signals).context)
                    if (auto signal = pick(signals))
                        if (signal.context)
                            connections ~= signal.connect((int) {});
                break;
            case 6:
                foreach (signal; signals)
                    if (signal.context)
                        signal.emit(1);
                break;
            case 7:
                if (started.length)
                    pick(started).cancel();
                if (started.length && !started[$ - 1].ended)
                    started[$ - 1].cancellation.request();
                break;
            case 8:
                if (uniform(0, 2, random))
                    context.close();
                else if (connections.length)
                    pick(connections).disconnect();
                break;
            case 9:
                rt.step(time += uniform(0, 3, random), uniform(0, 20, random));
                break;
            }
            enforce(rt.waitingTasks == rt.tasks.byValue.count!(t => t.state == TaskStatus.waiting));
            foreach (task; rt.tasks)
                enforce(task.runtime is rt && task.context.alive || task.context.retiring);
            size_t owned, live;
            foreach (each; contexts ~ rt.context)
            {
                owned += each.tasks.length;
                live += !each.closed;
            }
            enforce(owned == rt.tasks.length && live == rt.contexts);
        }
        rt.context.dispose();
        enforce(disposed == opened && !rt.tasks.length && !rt.waitingTasks
                && !rt.subscriptions.length && !rt.contexts);
    }
}

// A deadline or a cancellation belongs to the task that imports, not to the module.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    bool slow = true;
    rt.vm.registerDelegate("pause", delegate void() {
        import core.thread : Thread;

        if (slow)
            Thread.sleep(20.msecs);
    });
    rt.addModule("@project/slow.luau", "pause() return 7");
    rt.addModule("@project/broken.luau", "error('defect')");
    auto hurried = rt.start("return require('./slow')", "@project/hurried.luau");
    rt.step(0, StepBudget(4, 1000.msecs, 5.msecs));
    enforce(hurried.diagnostic.kind == Failure.timeout && !rt.stats.failedModules);
    slow = false;
    auto patient = rt.start("assert(require('./slow') == 7) assert(not pcall(require, './broken'))",
            "@project/patient.luau");
    immutable loaded = rt.stats.loadedModules;
    rt.step(1, 4);
    enforce(patient.status == TaskStatus.completed, patient.diagnostic.message);
    enforce(rt.stats.loadedModules == loaded + 1 && rt.stats.failedModules == 1);
}

// Only `task.wait` and the listener payload hand a value to a resumed function.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    auto entry = rt.start("assert(select('#', ...) == 0) assert(task.wait(2) == 2)", "entry");
    auto count = rt.vm.execute!Function(
            "return function(...) assert(select('#', ...) == 0) end", "scheduled");
    auto scheduled = rt.schedule(rt.context, count);
    rt.step(10, 8);
    rt.step(12, 8);
    enforce(entry.status == TaskStatus.completed, entry.diagnostic.message);
    enforce(scheduled.status == TaskStatus.completed, scheduled.diagnostic.message);
}

unittest
{
    import std.exception : enforce;
    import std.range : repeat;
    import std.array : join;

    static __gshared Completion!string latest;
    static void begin(Completion!string sink)
    {
        latest = sink;
    }

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.registerAsync!begin("begin");
    rt.vm.setGlobal("expected", 255);
    auto task = rt.start(q{
        local ok, reason = pcall(begin)
        assert(not ok and string.len(tostring(reason)) == expected)
    }, "failure");
    rt.step(0, 4);
    // The limit of 256 bytes falls inside a character.
    enforce(latest.fail("a" ~ "é".repeat(300).join) && !latest.fail("again"));
    rt.step(0, 4);
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
}

// Deny each heap growth in turn. Whatever fails, every owner is retired exactly once. Luau
// grows by pages, so live padding moves the denial to other operations.
unittest
{
    import std.exception : collectException, enforce;

    foreach (padding; 0 .. 40)
    {
        size_t completed;
        for (size_t ordinal = 1; !completed; ++ordinal)
        {
            enforce(ordinal < 5000, "Fault sweep did not terminate");
            auto rt = new Runtime;
            auto pad = rt.vm.load(compile(q{
                local kept = {}
                return function(count)
                    for i = 1, count do
                        kept[i] = { i, "padding" .. i, function() return kept end }
                    end
                end
            }, "padding"));
            auto grow = pad.call!Function();
            grow.call(padding * 5);
            int opened, disposed;
            immutable start = rt.vm.stats.growthAttempts;
            rt.vm.failGrowth(start + ordinal);
            collectException!LuauException({
                auto owner = rt.context.child();
                owner.own(() { ++disposed; });
                ++opened;
                auto signal = rt.newSignal!int(owner);
                auto listener = signal.connect((int) {});
                auto worker = rt.start(q{
                    local source = require("@std/signal").new()
                    source.event:connect(function() task.wait(1) end)
                    local waiter = task.spawn(function() source.event:wait(5) end)
                    task.wait(0)
                    source:emit(string.rep("x", 100))
                    task.join(waiter)
                    task.delay(3, function() end)
                }, "faults", owner);
                foreach (time; 0 .. 4)
                {
                    rt.step(time, 16);
                    if (!rt.closed)
                        signal.emit(time);
                }
                listener.disconnect();
                owner.close();
            }());
            if (rt.closed)
            {
                enforce(disposed == opened);
                continue;
            }
            size_t owned;
            void count(Context context)
            {
                owned += context.tasks.length;
                for (auto child = context.children.newest; child; child = child.siblings.older)
                    count(child);
            }

            count(rt.context);
            enforce(owned == rt.tasks.length);
            if (rt.vm.stats.growthAttempts < start + ordinal)
                completed = ordinal;
            rt.vm.failGrowth(0);
            rt.close();
            enforce(disposed == opened && !rt.tasks.length && !rt.contexts
                    && !rt.subscriptions.length && !rt.waiters.length && !rt.liveTimers
                    && !rt.queuedEvents && !rt.waitingTasks && !rt.liveReady && !rt.pending);
        }
    }
}
