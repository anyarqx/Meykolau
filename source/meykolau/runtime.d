module meykolau.runtime;

import meykolau.compiler;
import meykolau.vm;
import meykolau.async;
import meykolau.modules;
import meykolau.project;
import meykolau.schema;
import std.math : isFinite;
import std.sumtype : SumType, match;
import std.typecons : Nullable;
import std.algorithm : sort;
import core.time : convClockFreq, Duration, hnsecs, MonoTime, msecs;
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

    /// Called when a completion or a cancellation gives an idle runtime work, from the thread
    /// that caused it, which can also be the thread of the runtime. Post to the event loop of the
    /// host and return. `Runtime.close` waits for calls in progress and none starts afterwards, so
    /// a call that waits for that thread, or for a lock that it holds, never ends. See `WakeSignal`.
    void delegate() nothrow @nogc wake;

    /// Compiles entries and modules. A `Chunk` keeps the options that it was compiled with.
    CompileOptions compile;
    /// Receives each task failure once. It runs on the owner thread, inside `step`.
    void delegate(Diagnostic) errorSink;
    uint maxContexts = 1024;

    /// Subscriptions of the runtime, and native resources of each owner.
    uint maxConnections = 2048;
    /// Operations that wait for a gate, whose worker has not answered or whose result has not been
    /// delivered. The next one is refused.
    uint maxPending = 256;

    /// How long a script waits for an operation whose binding does not set `Completion.timeout`, on
    /// the real clock. `Duration.max` waits without a limit.
    Duration operationTimeout = 30_000.msecs;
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
    /// The owner, unless it is a task.
    private Context context;

    private this(Runtime rt, ref Owned!OwnedResource owner,
            void delegate() release, Context context = null)
    {
        rt.requireMutation();
        require(release !is null, Failure.argument, "Expected a cleanup delegate");
        require(owner.length < rt.maxConnections, Failure.limit, "OwnedResource limit");
        runtime = rt;
        dispose = release;
        home = &owner;
        this.context = context;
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
        if (context)
            context.settle();
    }
}

/// Script time of a context. See `Context.usage`.
struct ContextUsage
{
    /// How often a task ran until its next wait or its end.
    ulong runs;
    /// Real time of all the runs, and of the longest. The time between them does not count.
    Duration total, longest;
}

private struct Spent
{
    ulong runs;
    // Ticks of the clock, because a short run rounded to 100 ns would bias the sum.
    long total, longest;

    void add(Spent other)
    {
        import std.algorithm : max;

        runs += other.runs;
        total += other.total;
        longest = max(longest, other.longest);
    }

    ContextUsage report() const
    {
        static Duration elapsed(long ticks)
        {
            return hnsecs(convClockFreq(ticks, MonoTime.ticksPerSecond, 10_000_000));
        }

        return ContextUsage(runs, elapsed(total), elapsed(longest));
    }
}

/// A node of the ownership tree. Closing it cancels its tasks and retires everything that it and
/// its descendants own.
///
/// Three facts are independent. The status of a `Task` tells whether that task ended. `idle`
/// tells whether anything of this context can still act. `closed` tells whether it was retired.
/// A script that returned can leave listeners behind, so its context stays open and useful.
final class Context
{
    private Runtime runtime;
    private Context parent;
    private Links!Context siblings;
    private long id;

    // What it owns.
    private Owned!Context children;
    private Owned!Task tasks;
    private Owned!Subscription subscriptions;
    private Owned!Source sources;
    private Owned!OwnedResource resources;
    private ReferenceScope values;
    private ObjectScope instances;
    /// With what its descendants spent, also the ones that ended.
    private Spent spent;

    // How it ends.
    private bool retired, retiring;
    /// See `closeWhenIdle`. `served` holds once something of this context has ended.
    private bool transient, served, settling;
    private void delegate() nothrow terminal;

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

    /// End this context and its descendants. They refuse new work at once. What they own is
    /// released now or, inside a step or a script call, at the next safe point.
    void close()
    {
        runtime.checkThread();
        if (retired)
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

    // What the context owns.

    /// Create a context that ends no later than this one.
    Context child()
    {
        runtime.requireMutation();
        requireOpen();
        return new Context(runtime, this);
    }

    /// Compile a script and queue it as a task of this context.
    Task start(string source, string name)
    {
        runtime.requireMutation();
        runtime.machine.requireIdle();
        require(!runtime.stepping, Failure.runtime, "Cannot start during a step");
        requireOpen();
        auto fn = runtime.machine.load(compile(source, name, runtime.profile));
        scope (exit)
            fn.release();
        auto entry = runtime.enqueue(new Job(
                runtime.machine.insist(() => runtime.packJob.call!Table(fn))), this);
        entry.source = name;
        return entry;
    }

    /// Queue an existing function as a task of this context, without running it on the calling stack.
    Task schedule(Args...)(Function fn, Args args)
    {
        runtime.requireMutation();
        requireOpen();
        require(!runtime.modules.initializing, Failure.runtime,
                "A module that loads cannot start tasks");
        require(!runtime.current || (runtime.current.context.alive
                && !runtime.current.cancelRequested), Failure.runtime,
                "The calling task is ending");
        runtime.machine.seal();
        return runtime.enqueue(new Job(runtime.packJob.call!Table(fn, args)), this);
    }

    /// Queue the function that the module `id` returns, such as `@project/main`. The task itself imports
    /// the module, so a failure to load it is a failure of the task.
    Task startModule(Args...)(string id, Args args)
    {
        auto task = schedule(runtime.launchModule, id, args);
        task.source = id;
        return task;
    }

    /// Create an event source that ends with this context.
    Signal!Args newSignal(Args...)()
    {
        runtime.requireMutation();
        requireOpen();
        auto source = new Signal!Args(this, runtime.makeSignal.call!Table());
        sources.add(source);
        return source;
    }

    /// Hand a failure that the host found to `RuntimeOptions.errorSink`, as one of this context. Choose the
    /// line with `LuauException.at`. No task ends because of it.
    void report(LuauException failure)
    {
        runtime.checkThread();
        require(failure !is null, Failure.argument, "Expected a failure to report");
        Diagnostic facts = failure.diagnostic;
        facts.contextId = id;
        runtime.tellSink(facts);
    }

    /// Luau handles that live as long as this context.
    @property ReferenceScope references()
    {
        runtime.vm.check();
        requireOpen();
        if (!values)
        {
            values = runtime.vm.referenceScope();
            values.emptied = &settle;
        }
        return values;
    }

    /// Host objects that scripts can use as long as this context lives.
    @property ObjectScope objects()
    {
        runtime.requireMutation();
        requireOpen();
        if (!instances)
        {
            instances = runtime.vm.objectScope();
            instances.emptied = &settle;
        }
        return instances;
    }

    /// Run `release` once when this context ends. It cannot enter the VM or the scheduler.
    OwnedResource own(void delegate() release)
    {
        runtime.checkThread();
        requireOpen();
        return new OwnedResource(runtime, resources, release, this);
    }

    // Its state.

    /// Whether nothing of this context can act anymore. It has no task, not even a waiting one, no
    /// listener, signal, native resource, object, handle or child. Functions that a script left in
    /// a shared table do not count, because they act for the task that calls them.
    @property bool idle()
    {
        runtime.checkThread();
        return !tasks.length && !subscriptions.length && !sources.length
            && !resources.length && !children.length && (!instances
                    || instances.empty) && (!values || values.empty);
    }

    /// Whether this context ended and released everything.
    @property bool closed()
    {
        runtime.checkThread();
        return retired;
    }

    /// What the tasks of this context and of its descendants have spent, also those that ended. It
    /// stays readable after the end.
    @property ContextUsage usage()
    {
        runtime.checkThread();
        return spent.report;
    }

    /// Close this context at the first safe point where it is `idle` again. This call never closes
    /// it, not even one that is idle already. The next `Runtime.step` or `collect` does, and
    /// `hasImmediateWork` holds until then. A context that has not owned anything yet stays open and
    /// waits for its first work, so close it yourself if its first `start` fails.
    void closeWhenIdle()
    {
        runtime.checkThread();
        require(parent !is null, Failure.configuration, "The root context ends with the runtime");
        transient = true;
        if (served)
            settle();
    }

    /// A single bookkeeping notification at the end of this context, whatever caused it. Everything
    /// that it owned is released by then. No VM calls or scheduling.
    void onClose(void delegate() nothrow mark)
    {
        runtime.checkThread();
        require(!retired && mark && !terminal, Failure.runtime, "Closed or observed context");
        terminal = mark;
    }

    // Details.

    private bool alive()
    {
        for (Context ctx = this; ctx !is null; ctx = ctx.parent)
            if (ctx.retired || ctx.retiring)
                return false;
        return true;
    }

    /// A context that ends takes no new work.
    private void requireOpen()
    {
        require(alive, Failure.runtime, "Context closed");
    }

    /// Something of this context ended.
    private void settle()
    {
        served = true;
        if (!transient || settling || retired || retiring || !idle)
            return;
        settling = true;
        runtime.cleanup ~= &closeIfIdle;
    }

    private void closeIfIdle()
    {
        settling = false;
        if (!retired && !retiring && idle)
            dispose();
    }

    private void dispose()
    {
        if (retired)
            return;

        // Admission stops for the whole subtree here, because `alive` consults every ancestor.
        retiring = true;
        Context ctx = this;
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
            {
                above.children.remove(ctx);
                above.settle();
            }

            if (ctx is this)
                break;
            ctx = above;
        }

        runtime.maintain();
    }

    /// Retire what this context owns itself, after its children.
    private void release()
    {
        retired = true;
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
                runtime.disown(subscription);
        }

        if (values)
            values.close();
        --runtime.contexts;
        runtime.announce(terminal);
    }
}

/// A function with its arguments, as task.luau packs them. The listeners and the waits of one event
/// share it.
private final class Job
{
    private Table table;
    private uint uses;
    /// A script holds the handle of the task and reads its status there.
    private bool observed;

    this(Table table, bool observed = false)
    {
        this.table = table;
        this.observed = observed;
    }

    Job share()
    {
        ++uses;
        return this;
    }

    void release()
    {
        if (!--uses)
            table.release();
    }
}

/// Host view of one unit of script work. It stays readable after the task ends.
final class Task
{
    private Runtime runtime;
    private Context context;
    private Links!Task siblings;
    private long id;
    private TaskStatus state;
    private string source;
    private Diagnostic* failure;
    private Cancellation token;

    /// What the task runs. It stays after the start only if a script holds the handle of the task.
    private Job job;
    /// The coroutine of a task that waits. See task.luau.
    private Coroutine executor;
    /// The coroutine that may wait, once it has waited. It is compared and never followed.
    private const(void)* thread;

    // What the task waits for, and its place in the queues.
    private Wake wake;
    private long waitId;
    private Table waitList;
    private Subscription subscription;
    private Task joining;
    private Owned!(Task, "peers") joiners;
    /// Neighbors among the listeners of a subscription until the task starts, and among the
    /// tasks that join the same one afterwards.
    private Links!Task peers;
    private bool timed, eventQueued, queued;
    private double deadline;
    private ulong sequence;

    // What its end does.
    private Owned!OwnedResource resources;
    private bool retireOwnerOnFailure;
    private void delegate(TaskStatus) nothrow terminal;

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

    /// A token that can cancel this task from any thread.
    @property Cancellation cancellation()
    {
        checkThread();
        return token;
    }

    /// Cancel from the owner thread. A task that is running is interrupted and then ends.
    void cancel()
    {
        checkThread();
        if (!ended)
            runtime.cancel(id);
    }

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

    private void checkThread()
    {
        runtime.machine.threadCheck();
    }

    private bool ended() const
    {
        return state >= TaskStatus.completed;
    }

    private bool cancelRequested()
    {
        return token.requested;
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
    /// The listener that a new task calls, or zero.
    long listener;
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

private enum WaitFailure
{
    signalClosed,
    signalTimedOut,
    operationTimedOut
}

/// What a resumed task receives. A task waits for one thing at a time.
private alias Wake = SumType!(Proceed, Slept, Joined, WaitFailure, Pending, Job);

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
    Connection connection;
    Links!Subscription siblings;
    /// The signal of a script that can emit to this listener, and its other listeners.
    Origin origin;
    Links!Subscription peers;
    /// Admitted listener tasks that have not started.
    Owned!(Task, "peers") jobs;
}

/// The producer side of a signal that a script created. Luau owns it, so its listeners end when
/// the collector finds that nothing can emit anymore.
private final class Origin
{
    Runtime runtime;
    Owned!(Subscription, "peers") listeners;

    this(Runtime runtime)
    {
        this.runtime = runtime;
    }

    long subscribe()
    {
        return runtime.subscribe(this);
    }

    void lost() nothrow
    {
        runtime.cleanup ~= &release;
    }

    private void release()
    {
        while (auto listener = listeners.newest)
        {
            // A script can still hold the connection.
            runtime.disown(listener);
            runtime.unsubscribe(listener);
        }
    }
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
    /// Pending operations that wait for a gate, and operations that no task waits for anymore but
    /// whose worker has not answered.
    size_t queuedOperations, abandonedOperations;
    /// Tasks that ended since the runtime started.
    size_t completed, failed, cancelled;
    /// Completion payload, and triggered listeners and waits, that have not been delivered.
    size_t queuedBytes, peakQueuedBytes, queuedEvents;
    /// Catalog size and cached outcomes.
    size_t modules, loadedModules, failedModules;
}

/// A VM with managed tasks, modules, signals and external completions.
///
/// Every member belongs to the thread that created the runtime, except `Completion` and
/// `Cancellation.request`. Call `close` before releasing it.
final class Runtime
{
    private VM machine;
    private Modules modules;
    private CompileOptions profile;
    private Context root;
    private bool stepping, closed;

    // Entry points of the Luau side. See `installLibrary`.
    private Function importHosted, packJob, startJob, continueTask, launchModule,
        makeSignal, connectSource, observeSource, emitSource, closeSource, detachListener;
    private Table executors;

    // Limits.
    private uint maxContexts, maxConnections, maxPending, maxTasks, maxTimers, maxQueuedEvents;
    private Duration operationTimeout;

    // Tasks. Identities are never reused, so an outdated handle cannot reach a later owner.
    private Task[long] tasks;
    private Task current;
    private long nextContext, nextWait, nextConnection, nextId;
    private uint contexts;
    private size_t waitingTasks, completed, failed, cancelled;

    // What runs next.
    private Task[] ready, deferred;
    private size_t head, liveReady;
    private BinaryHeap!(Timer[], later) timers;
    private uint liveTimers;
    private ulong sequence;
    private double now = 0;
    private bool sampled;

    // Cancellation.
    private CancellationQueue requests;
    private Cancellation request;
    /// Tasks that remain to be retired after cancellation of the whole VM.
    private long[] doomed;

    // Operations outside.
    private Mailbox channel;
    private Waker wake;
    /// Operations that a task waits for, and the ones that only owe an answer.
    private uint pending, orphans;
    /// No operation expires before this. It can be early, and the search that follows corrects it.
    /// Without a pending operation there is none.
    private MonoTime expiry = MonoTime.max;

    // Signals.
    private Subscription[long] subscriptions;
    private Task[long] waiters;
    private uint queuedEvents;
    private Dispatch* dispatch;
    /// Where the waits of the signal that is closing start in the ready queue.
    private size_t closingFrom;

    /// Idempotent retirement in request order. Only already-admitted owners enter and no closure calls
    /// user code.
    private void delegate()[] cleanup;
    private size_t failedCleanup;
    private void delegate(Diagnostic) errorSink;
    /// See `onStepEnd`, and whether one of them has something left.
    private bool delegate(bool)[] endings;
    private bool leftover;
    private string delegate(OpaqueUserdata) moduleRequest;

    /// Create the VM and install `task`, `require` and `@std/signal`.
    this(RuntimeOptions options = RuntimeOptions.init)
    {
        machine = new VM(options.vm);
        scope (failure)
            machine.shutdown();
        profile = options.compile;
        errorSink = options.errorSink;

        maxContexts = options.maxContexts;
        maxConnections = options.maxConnections;
        maxPending = options.maxPending;
        maxTasks = options.maxTasks;
        maxTimers = options.maxTimers;
        maxQueuedEvents = options.maxQueuedEvents;
        operationTimeout = options.operationTimeout;
        requireTimeout(operationTimeout);

        wake = new Waker(options.wake);
        requests = new CancellationQueue(wake);
        machine.cancellation.attach(requests);
        channel = new Mailbox(options.completionBytes, wake);
        machine.scheduler = Scheduler(channel, &open, &opened, &withdraw);
        timers = heapify!later(cast(Timer[]) null);

        modules = new Modules(machine, options.modules, profile);
        root = new Context(this, null);
        installLibrary();
        machine.claim();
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
        {
            machine.shutdown();
            wake.close();
        }

        channel.detach();
        errorSink = null;
        moduleRequest = null;
        modules.close();
        root.dispose();
        timers = heapify!later(cast(Timer[]) null);
        cleanup = null;
        doomed = null;
        ready = deferred = null;
        endings = null;
    }

    // What the runtime tells about itself.

    /// The VM, for registration and synchronous calls. The runtime closes it.
    @property VM vm()
    {
        checkThread();
        return machine;
    }

    /// The root of the ownership tree. It ends with the runtime.
    @property Context context()
    {
        checkThread();
        return root;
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
        result.queuedOperations = channel.queued;
        result.abandonedOperations = orphans;
        result.completed = completed;
        result.failed = failed;
        result.cancelled = cancelled;
        result.queuedBytes = bytes[0];
        result.peakQueuedBytes = bytes[1];
        result.queuedEvents = queuedEvents;
        result.modules = modules.count;
        result.loadedModules = modules.loaded;
        result.failedModules = modules.failed;
        return result;
    }

    /// How many native cleanups threw. It stays readable after `close`.
    @property size_t cleanupFailures()
    {
        checkThread();
        return failedCleanup;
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

    // Time.

    /// Step with the default time budget.
    StepResult step(double time, uint resumes)
    {
        return step(time, StepBudget(resumes));
    }

    /// Deliver cancellations, completions and due timers, then resume tasks in order.
    ///
    /// `time` is in seconds on a clock of the host that never goes back. Timers, `task.wait` and waits
    /// on signals use it. The budgets and the time limits of operations use the real clock.
    StepResult step(double time, StepBudget budget)
    {
        // An empty step needs no clock.
        immutable start = tasks.length || cleanup.length || endings.length
            ? MonoTime.currTime : MonoTime.init;
        require(budget.elapsed > Duration.zero && budget.elapsed <= int.max.msecs
                && budget.perResume > Duration.zero, Failure.argument, "Invalid step duration");
        requireMutation();
        machine.requireIdle();
        require(!stepping && isFinite(time) && (!sampled || time >= now),
                Failure.runtime, "Invalid scheduler step");

        machine.relieve();
        settle();
        sampled = true;
        now = time;
        if (!tasks.length)
        {
            clearQueues();
            if (!endings.length || !budget.resumes)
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
        immutable end = start + budget.elapsed;
        immutable complete = !budget.resumes || admitDue(start, budget.elapsed);
        immutable unfinished = !complete || request || doomed.length || timerDue;
        immutable resumed = runTasks(budget, end);
        return report(resumed, unfinished, resumed == budget.resumes || MonoTime.currTime >= end);
    }

    /// Run `action` at the end of the tasks of each step, as code of the host and not of a task. There it can
    /// call functions of the VM, which cannot wait or start tasks then, and `Context.schedule` what the rest
    /// of the budget still runs in the same step. `action` runs again after that.
    ///
    /// It receives whether every task that was due ran, and returns whether it has something left for the
    /// next step, so that `pause` does not let the host sleep. `StepBudget.perResume` limits its calls too. A
    /// failure that it throws goes to the sinks of the runtime.
    void onStepEnd(bool delegate(bool drained) action)
    {
        machine.check();
        require(action !is null, Failure.argument,
                "Expected something to run at the end of a step");
        endings ~= action;
    }

    /// How long the host can sleep at `time`, on the clock of `step`, unless `RuntimeOptions.wake` calls
    /// earlier. Zero means that a step would do something now, and `Duration.max` that only `wake` can
    /// bring work. Anything else is rounded up to whole milliseconds, so the work is due afterwards.
    Duration pause(double time)
    {
        import std.algorithm : max, min;
        import std.math : ceil;

        require(isFinite(time) && (!sampled || time >= now), Failure.argument, "Invalid pause time");
        if (hasImmediateWork)
            return Duration.zero;
        dropDeadTimers();
        auto left = Duration.max;
        if (!timers.empty)
        {
            immutable wait = max(0.0, ceil((timers.front.deadline - time) * 1000));
            // A host adds the pause to its clock. Half of the range leaves room for the sum.
            if (wait < Duration.max.total!"msecs" / 2)
                left = msecs(cast(long) wait);
        }
        if (expiry != MonoTime.max)
        {
            immutable wait = max(Duration.zero, expiry - MonoTime.currTime);
            left = min(left, msecs((wait + 1.msecs - 1.hnsecs).total!"msecs"));
        }
        return left;
    }

    /// Whether a step would do something now, apart from a timer. See `pause`.
    bool hasImmediateWork()
    {
        machine.check();
        return liveReady || leftover || cleanup.length || (tasks.length && cancellationPending)
            || channel.ready || (expiry != MonoTime.max && expiry <= MonoTime.currTime);
    }

    /// Collect the garbage of scripts, and close at once what `closeWhenAbandoned` and forgotten
    /// signals of scripts leave to the collector. Call it between steps.
    void collect()
    {
        machine.requireIdle();
        require(!stepping, Failure.runtime, "Collection requested during step");
        machine.collect();
        settle();
    }

    // Modules.

    /// Add one source under its canonical name, such as `@project/name.luau`.
    void addModule(string id, string source)
    {
        modules.add(id, source);
    }

    /// Add a module that was compiled earlier.
    void addModule(Chunk artifact)
    {
        modules.add(artifact);
    }

    /// Add every source of a project below `@project`. See `Project.compile` to reuse its bytecode.
    void addProject(Project project)
    {
        machine.check();
        project.each((id, source, chunk) {
            if (chunk)
                addModule(chunk);
            else
                addModule(id, source);
        });
    }

    /// Publish hand-written bindings as `@native/name`.
    void registerModule(string id, ManualBinding[] bindings)
    {
        publishModule(id, {
            Declaration[] members;
            auto exports = machine.manualTable(bindings, members);
            machine.registry.addModule(id, members);
            return exports;
        });
    }

    /// Publish the `@Expose` members of a D module as `@native/name`.
    void registerModule(alias api)(string id)
    {
        buildModule!api(id);
    }

    /// Publish the `@Expose` methods of these objects as the functions of `@native/name`. Scripts pass no
    /// receiver. The module keeps the objects as long as the runtime.
    void registerModule(Objects...)(string id, Objects objects)
            if (Objects.length && is(Objects[0] == class))
    {
        foreach (object; objects)
            demand(object !is null, Failure.argument, "The module " ~ id ~ " expects an object");
        buildModule!Objects(id, objects);
    }

    /// Hide a module of the host. Only the modules `importers` can import `id`, at their top level while they
    /// load. For any other script it does not exist, and no description or analysis file mentions it. Add
    /// all of them before, and name them as scripts do, such as `@native/shop`.
    void restrictModule(string id, string[] importers...)
    {
        modules.restrict(id, importers);
    }

    /// Let scripts write `@name/path` for modules below `root`.
    void addAlias(string name, string root)
    {
        modules.addAlias(name, root);
    }

    /// Resolve an application handle to a catalog request. Called before every
    /// cache lookup, so a retired handle cannot retain import authority.
    void resolveModuleHandles(string delegate(OpaqueUserdata) resolve)
    {
        machine.configuring("the module resolver");
        require(resolve !is null && !moduleRequest, Failure.configuration,
                "Expected one module resolver");
        moduleRequest = resolve;
    }

    /// Read the result of the module `id`, as `require` does in a script. It works inside `readOnly`,
    /// where a module that loads for the first time cannot have effects. The caller releases handles.
    T importModule(T)(string id)
    {
        machine.check();
        return importHosted.callAs!T(id, id);
    }

    /// A workspace for editors and analyzers, by path. It contains the source of the whole catalog,
    /// so treat it as private.
    string[string] analysisFiles(string identity = "@host")
    {
        machine.check();
        return modules.analysisFiles(identity);
    }

    // Decisions without effects.

    /// Scope administrative admission to a synchronous host check. An attempted
    /// forbidden effect rejects the check even if a script catches the error.
    void readOnly(scope void delegate() action)
    {
        requireMutation();
        require(action !is null, Failure.argument, "Expected a check to run");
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

    /// Fail if this call happens inside `readOnly` or `decide`. Bound functions do it
    /// themselves unless they are marked with `@Query`.
    void requireMutation()
    {
        machine.check();
        machine.effect();
    }

    // The Luau side.

    /// Connect the scheduler to the Luau side of tasks, signals and imports. Those closures
    /// hold every authority that scripts have over the scheduler.
    private void installLibrary()
    {
        auto keep = Keeper(machine);
        auto fail = machine.bind(&failLibrary, true);
        machine.install("require", keep.bind(&importRequest, true));
        importHosted = machine.bind((string id) => modules.lookup(null, id), true);
        installTasks(keep, fail);
        installSignals(keep, fail);
        machine.registry.includeRuntime();
        modules.addLibrary("@std/json", &standardModule!("json.luau", "@std/json"), fail,
                analysisHeader ~ publicTypes!"json.luau" ~ "return (nil :: unknown) :: Json\n",
                &readJsonNull);
    }

    /// Releases at its end what only the installation of a library needs.
    private struct Keeper
    {
        private VM machine;
        private Function[] functions;

        @disable this(this);

        ~this()
        {
            foreach (ref Function fn; functions)
                fn.release();
        }

        Function keep(Function fn)
        {
            functions ~= fn;
            return fn;
        }

        Function bind(D)(D handler, bool query = false)
        {
            return keep(machine.bindInternal(handler, query));
        }

        /// The function that a library chunk returns.
        Function factory(string file, string name)()
        {
            return keep(keep(machine.loadChunk(standardModule!(file, name))).call!Function());
        }
    }

    private void installTasks(ref Keeper keep, Function fail)
    {
        alias Library = Returns!(Table, Table, Function, Function, Function, Function);

        auto create = keep.factory!("task.luau", "@std/task")();
        auto parts = create.call!Library(keep.bind(&admit), keep.bind(&arm),
                keep.bind(&cancel), keep.keep(machine.taskErrorHandler()),
                keep.bind(&checkpoint), keep.bind(&joinTask), importHosted, fail);
        scope (exit)
            parts[0].release();
        machine.install("task", parts[0]);
        executors = parts[1];
        packJob = parts[2];
        startJob = parts[3];
        continueTask = parts[4];
        launchModule = parts[5];
    }

    private void installSignals(ref Keeper keep, Function fail)
    {
        alias Library = Returns!(Table, Function, Function, Function,
                Function, Function, Function);

        void delegate(long) disconnect = &unsubscribe;
        auto create = keep.factory!("signal.luau", "@std/signal-factory")();
        auto parts = create.call!Library(keep.bind(() => subscribe(null)),
                keep.bind(() => transfer(openOrigin())), keep.bind(disconnect),
                keep.bind(&admitEvents), keep.bind(&armSignal),
                keep.bind(&closeWait), keep.bind(&requireMutation), fail);
        scope (exit)
            parts[0].release();
        modules.addValue("@std/signal", parts[0],
                analysisHeader ~ "return (nil :: unknown) :: SignalLibrary\n");
        makeSignal = parts[1];
        observeSource = parts[2];
        connectSource = parts[3];
        emitSource = parts[4];
        closeSource = parts[5];
        detachListener = parts[6];
    }

    /// One function for each signal of a script. Its collection tells that nothing can emit.
    private Function openOrigin()
    {
        auto origin = new Origin(this);
        return machine.bindWatched(&origin.subscribe, false, &origin.lost);
    }

    /// The VM prints `json.null` by its identity, which lives as long as the module.
    private void readJsonNull(Value library)
    {
        library.match!((Table json) {
            Table null_ = json.get!Table("null");
            scope (exit)
                null_.release();
            machine.jsonNull = null_.identity;
        }, (_) {});
    }

    /// The Luau libraries raise their errors here, so that scripts receive a `HostError`.
    private void failLibrary(string code, string message)
    {
        import std.traits : EnumMembers;

        auto kind = code == "closed" ? Failure.invalidReference : Failure.argument;
        foreach (known; EnumMembers!Failure)
            if (code == codeOf(known))
                kind = known;
        throw new LuauException(kind, message, code);
    }

    private Value importRequest(Value input)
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
        return modules.lookup(machine.caller(), request);
    }

    // Details of the modules.

    private template buildModule(sources...)
    {
        void buildModule(Objects...)(string id, Objects objects)
        {
            publishModule(id, {
                auto exports = machine.newTable();
                scope (failure)
                    exports.release();
                auto binder = ModuleBinder!Objects(machine, exports, objects);
                machine.registry.buildModule!(ModuleBinder!Objects, sources)(id, &binder);
                exports.freeze();
                return exports;
            });
        }
    }

    private void publishModule(string id, scope Table delegate() build)
    {
        import std.algorithm : startsWith;

        machine.configuring(id);
        demand(id.startsWith("@native/"), Failure.configuration,
                "A native module lives below @native: " ~ id);
        scope (failure)
            close();
        auto exports = build();
        scope (exit)
            exports.release();
        modules.addValue(id, exports);
    }

    version (MeykolauTests) package(meykolau) Chunk precompiled(string id)
    {
        return modules.artifact(id);
    }

    // Safe points and cleanup.

    private void checkThread()
    {
        machine.threadCheck();
        require(!machine.cleaning, Failure.runtime, "Scheduler unavailable during cleanup");
    }

    /// Run what waits for a safe point. The runtime cannot continue after a failure here.
    private void settle()
    {
        scope (failure)
            close();
        flushCleanup();
    }

    private void flushCleanup()
    {
        // Retiring a child can leave its parent idle.
        while (cleanup.length)
        {
            auto batch = cleanup;
            cleanup = null;
            foreach (dispose; batch)
                dispose();
        }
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

    /// Tell an observer that something ended. It can only keep its own books.
    private void announce(Args...)(ref void delegate(Args) nothrow observer, Args facts)
    {
        if (!observer)
            return;
        immutable outer = machine.cleaning;
        machine.cleaning = true;
        scope (exit)
            machine.cleaning = outer;
        observer(facts);
        observer = null;
    }

    // The parts of a step.

    /// Without a task, whatever is still queued belongs to tasks that ended.
    private void clearQueues()
    {
        doomed = null;
        ready = deferred = null;
        head = 0;
        if (!timers.empty)
            timers = heapify!later(cast(Timer[]) null);

        while (takeRequest())
        {
        }
        while (orphans && accept())
        {
        }
    }

    /// Queue what became due, and report whether no source of work was left behind. Each one gets a share
    /// of the time and the resumes keep the last one. A scan that does not finish stays owned by the
    /// runtime.
    private bool admitDue(MonoTime start, Duration elapsed)
    {
        immutable quarter = elapsed / 4;
        immutable end = start + elapsed;
        retireCancelled(start + quarter);
        immutable received = receive(start + 2 * quarter);
        promote(end - quarter);
        immutable expired = expireOperations(start, end - quarter);

        if (MonoTime.currTime < end)
        {
            ready ~= deferred;
            deferred = null;
        }
        return received && expired;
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

    /// Queue the tasks of finished operations until `end`, start the operations that waited for
    /// their places under the same limit, and report whether nothing was left behind.
    private bool receive(MonoTime end)
    {
        while (MonoTime.currTime < end && accept())
        {
        }
        channel.advance(end, (Pending operation, Exception failure) {
            auto error = machine.explain(failure);
            operation.refuse(error.diagnostic.kind, error.msg, error.diagnostic.code);
        });
        return !channel.ready;
    }

    /// Take one answer and report whether there was one.
    private bool accept()
    {
        auto operation = channel.pop();
        if (!operation)
            return false;
        if (operation.wanted)
        {
            queue(tasks[operation.task]);
        }
        else
            --orphans;
        return true;
    }

    /// Queue the tasks of due timers until `end`.
    private void promote(MonoTime end)
    {
        while (!timers.empty && MonoTime.currTime < end)
        {
            Timer timer = timers.front;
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
                task.wake = WaitFailure.signalTimedOut;
            }
            queue(task);
        }
    }

    /// End the waits for operations that were due at `clock`, oldest first and at least one of them
    /// even after `end`, and report whether nothing was left behind.
    private bool expireOperations(MonoTime clock, MonoTime end)
    {
        import std.algorithm : min;
        import std.typecons : Tuple;

        if (expiry == MonoTime.max || expiry > clock)
            return true;
        alias Overdue = Tuple!(MonoTime, "due", long, "task", Pending, "operation");
        Overdue[] overdue;
        auto next = MonoTime.max;

        foreach (id, Task task; tasks)
        {
            Pending operation = task.wake.match!((Pending waiting) => waiting, _ => Pending.init);
            if (!operation || operation.deadline == MonoTime.max)
                continue;

            // An answer came first, although its task has not run or the step has not read it.
            if (operation.arrived)
                continue;
            if (operation.deadline > clock)
                next = min(next, operation.deadline);
            else
                overdue ~= Overdue(operation.deadline, id, operation);
        }

        bool started;
        foreach (Overdue entry; overdue.sort)
        {
            if (started && MonoTime.currTime >= end)
                return false;
            started = true;
            Task task = tasks[entry.task];
            task.wake = WaitFailure.operationTimedOut;
            abandon(entry.operation, CancelReason.timedOut);
            queue(task);
        }

        expiry = next;
        return true;
    }

    /// Run what is due, and then what the host does at the end. That can queue tasks, which the rest of the
    /// budget still admits. Return how many tasks ran.
    private uint runTasks(StepBudget budget, MonoTime end)
    {
        auto resumed = runReady(budget, end);
        if (!endings.length || !budget.resumes)
            return resumed;

        while (true)
        {
            conclude(budget.perResume);
            // What a script deferred belongs to the next step.
            if (!ready.length || resumed >= budget.resumes || MonoTime.currTime >= end)
                return resumed;
            auto rest = budget;
            rest.resumes -= resumed;
            resumed += runReady(rest, end);
        }
    }

    /// See `onStepEnd`.
    private void conclude(Duration limit)
    {
        immutable drained = !ready.length;
        leftover = false;
        machine.restrictExecution(limit);
        scope (exit)
            machine.restrictExecution();
        foreach (action; endings)
        {
            try
                leftover |= action(drained);
            catch (LuauException failure)
                root.report(failure);
            catch (Exception failure)
                machine.reportNative(failure);
        }
        flushCleanup();
    }

    /// Run the queue in order, with what joins it meanwhile, and return how many tasks ran.
    private uint runReady(StepBudget budget, MonoTime end)
    {
        uint resumed;
        auto clock = MonoTime.currTime;
        while (head < ready.length && resumed < budget.resumes && clock < end)
        {
            auto task = dequeue();
            if (task.id !in tasks)
                continue;

            if (!task.context.alive || task.cancelRequested || machine.cancellation.requested)
            {
                finish(task, TaskStatus.cancelled);
                clock = MonoTime.currTime;
                continue;
            }

            ++resumed;
            auto owner = task.context;
            run(task, budget.perResume);
            machine.relieve();
            // The reading that admits the next task also measures this one.
            immutable begun = clock;
            clock = MonoTime.currTime;
            immutable ticks = clock.ticks - begun.ticks;
            for (Context ctx = owner; ctx; ctx = ctx.parent)
                ctx.spent.add(Spent(1, ticks, ticks));

            if (cleanup.length)
            {
                flushCleanup();
                clock = MonoTime.currTime;
            }
        }

        ready = head == ready.length ? null : ready[head .. $];
        head = 0;
        flushCleanup();
        return resumed;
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
        catch (LuauException failure)
            settleFailure(task, failure, contextId);
    }

    /// End a task that raised an error. It can have ended already, with its context.
    private void settleFailure(Task task, LuauException failure, long contextId)
    {
        auto cause = failure.diagnostic;
        task.failure = new Diagnostic(cause.kind, failure.msg,
                cause.source.length ? cause.source : task.source, cause.trace,
                task.id, contextId, cause.code);
        if (task.id !in tasks)
            return;

        if (task.cancelRequested || machine.cancellation.requested)
        {
            finish(task, TaskStatus.cancelled);
            return;
        }

        finish(task, TaskStatus.failed);
        // The sink is code of the host and not of the task.
        current = null;
        tellSink(*task.failure);
    }

    private void tellSink(Diagnostic failure)
    {
        if (!errorSink)
            return;
        try
            errorSink(failure);
        catch (Exception)
        { /* A host observer cannot abort scheduler cleanup. */ }
    }

    /// What a step leaves. `stopped` tells that a budget ended it.
    private StepResult report(uint resumed, bool unfinished, bool stopped)
    {
        dropDeadTimers();
        StepResult result;
        result.resumed = resumed;
        result.ready = liveReady;
        result.pending = tasks.length;
        result.pendingExternal = pending != 0;
        if (!timers.empty)
            result.nextWake = timers.front.deadline;
        result.budgetExhausted = unfinished || (stopped && (hasImmediateWork || timerDue));
        return result;
    }

    private bool timerDue()
    {
        return !timers.empty && timers.front.deadline <= now;
    }

    private bool cancellationPending()
    {
        return request || !requests.empty || machine.cancellation.requested;
    }

    private void dropDeadTimers()
    {
        while (!timers.empty && !timers.front.live)
            timers.removeFront();
    }

    // Tasks and their queue.

    private Task enqueue(Job job, Context owner, Admission mode = Admission.ready, double delay = 0)
    {
        job.share();
        scope (failure)
            job.release();
        require(tasks.length < maxTasks, Failure.limit, "Task limit");
        auto deadline = wakeTime(delay);

        auto task = new Task;
        task.id = identity(nextId);
        task.runtime = this;
        if (current)
            task.source = current.source;
        task.token = new Cancellation(requests, task.id);
        task.context = owner;
        task.job = job;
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

    private long admit(Table job, int mode, double delay)
    {
        requireMutation();
        require(!modules.initializing && current !is null && current.context.alive
                && !current.cancelRequested, Failure.runtime,
                "Task admission requires a running task");
        return enqueue(new Job(job.retain(), true), current.context, cast(Admission) mode, delay)
            .id;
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

    private void setStatus(Task task, TaskStatus state)
    {
        waitingTasks += (state == TaskStatus.waiting) - (task.state == TaskStatus.waiting);
        task.state = state;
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

    // How a task runs and ends.

    /// Run a task until its next wait and report whether it ended.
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

    private Continuation continuation(Task task)
    {
        Nullable!Table job;
        if (task.job)
            job = task.job.table;
        return Continuation(continueTask, task.executor, job);
    }

    private bool deliver(Task task, Proceed start)
    {
        if (task.executor != Coroutine.init)
            return continuation(task).advance();

        Nullable!long listener;
        if (start.listener)
            listener = start.listener;
        auto executor = startJob.call!Executor(task.job.table, listener).thread;
        if (!task.job.observed)
            releaseJob(task);
        if (executor == Coroutine.init)
            return true;
        task.executor = executor;
        return false;
    }

    private bool deliver(Task task, Slept sleep)
    {
        return continuation(task).resume(now - sleep.since);
    }

    private bool deliver(Task task, Joined join)
    {
        import std.conv : to;

        return continuation(task).resume(join.outcome.to!string);
    }

    private bool deliver(Task task, WaitFailure failure)
    {
        final switch (failure)
        {
        case WaitFailure.signalClosed:
            return continuation(task)
                .reject(Failure.invalidReference, "Signal closed", "closed");
        case WaitFailure.signalTimedOut:
            return continuation(task)
                .reject(Failure.timeout, "Signal wait timed out");
        case WaitFailure.operationTimedOut:
            return continuation(task)
                .reject(Failure.timeout, "Operation timed out");
        }
    }

    private bool deliver(Task task, Pending operation)
    {
        endPending();
        return operation.resume(continuation(task));
    }

    private bool deliver(Task task, Job payload)
    {
        scope (exit)
            payload.release();
        return continuation(task).resume(payload.table);
    }

    private void cancel(long id)
    {
        requireMutation();
        auto entry = id in tasks;
        if (!entry)
            return;

        Task task = *entry;
        task.token.mark();
        // The one that is running is interrupted first.
        if (task is current)
            return;
        finish(task, TaskStatus.cancelled);
        maintain();
    }

    private void finish(Task task, TaskStatus status)
    {
        if (status == TaskStatus.cancelled)
            task.failure = cancellationOf(task);
        // Nothing that fails on the Luau side keeps the task alive.
        scope (exit)
            retire(task, status);

        detach(task);
        if (closed || status == TaskStatus.completed)
            return;

        // The Luau side shows every other status by itself.
        auto observed = task.job && task.job.observed ? task.job.table : Table.init;
        if (task is current || task.executor != Coroutine.init || observed != Table.init)
            machine.retire(executors, task.executor, task is current, observed,
                    status == TaskStatus.failed ? "failed" : "cancelled");
    }

    /// Why a cancelled task ended, with the place where it stood if that is known.
    private Diagnostic* cancellationOf(Task task)
    {
        immutable message = machine.cancellation.requested
            ? "VM execution cancelled" : "Task cancelled";
        immutable source = task.failure ? task.failure.source : task.source;
        immutable trace = task.failure ? task.failure.trace : null;
        return new Diagnostic(Failure.cancelled, message, source, trace,
                task.id, task.context.id, codeOf(Failure.cancelled));
    }

    /// Release everything that a task holds on the side of D and tell whoever waits for its end.
    private void retire(Task task, TaskStatus status)
    {
        task.token.retire();
        setStatus(task, status);
        while (task.resources.newest)
            task.resources.newest.close();

        unqueue(task);
        releaseTimer(task);
        releaseEvent(task);
        task.wake.match!((Job payload) => payload.release(), (Pending operation) {
            abandon(operation, closed ? CancelReason.closed : CancelReason.cancelled);
        }, (_) {});
        task.wake = Proceed();
        task.context.tasks.remove(task);
        tasks.remove(task.id);

        leaveJoined(task);
        task.joiners.drain((Task waiter) { continueJoiner(waiter, status); });
        task.executor.release();
        task.executor = Coroutine.init;
        releaseJob(task);

        if (status == TaskStatus.failed && task.retireOwnerOnFailure)
            task.context.close();
        task.context.settle();
        task.context = null;
        failed += status == TaskStatus.failed;
        cancelled += status == TaskStatus.cancelled;
        completed += status == TaskStatus.completed;
        announce(task.terminal, status);
    }

    private void leaveJoined(Task task)
    {
        if (!task.joining)
            return;
        task.joining.joiners.remove(task);
        task.joining = null;
    }

    /// The task that `waiter` joined has ended. It continues in this step, in its turn.
    private void continueJoiner(Task waiter, TaskStatus outcome)
    {
        waiter.joining = null;
        if (closed || !waiter.context.alive)
            return;
        waiter.wake = Joined(outcome);
        queue(waiter);
    }

    private void releaseJob(Task task)
    {
        if (!task.job)
            return;
        task.job.release();
        task.job = null;
    }

    // What a task waits for.

    /// The current task is about to wait. Its context may already be retiring, and then
    /// the next safe point cancels the wait.
    private void requireSuspendable()
    {
        machine.check();
        require(!modules.initializing, Failure.runtime, "A module cannot wait while it loads");
        require(current && current.state == TaskStatus.running
                && !current.cancelRequested, Failure.runtime, "Waiting requires a running task");
        auto running = machine.runningThread;
        require(running && (running is current.thread || machine.managedThread(executors)), Failure.runtime,
                "Waiting is not possible in a coroutine of the script or inside a library callback");
        current.thread = running;
    }

    private Suspended checkpoint()
    {
        requireSuspendable();
        setStatus(current, TaskStatus.waiting);
        queue(current, true);
        return Suspended();
    }

    private Suspended arm(Nullable!double delay)
    {
        requireSuspendable();
        current.deadline = wakeTime(delay.get(0));
        current.sequence = nextSequence();
        reserveTimer(current);
        scope (failure)
            releaseTimer(current);
        setStatus(current, TaskStatus.waiting);
        current.wake = Slept(now);
        return Suspended();
    }

    private Suspended joinTask(long id)
    {
        requireSuspendable();
        Task* entry = id in tasks;
        require(entry !is null, Failure.runtime, "Invalid task handle");
        for (Task ancestor = *entry; ancestor; ancestor = ancestor.joining)
            require(ancestor !is current, Failure.runtime, "Cyclic task join");
        setStatus(current, TaskStatus.waiting);
        current.joining = *entry;
        entry.joiners.add(current);
        return Suspended();
    }

    /// Admit an operation. The binding prepares it next.
    private void open(Pending operation)
    {
        requireSuspendable();
        require(pending + orphans < maxPending, Failure.limit, "Pending operation limit");
        operation.task = current.id;
        operation.limit = operationTimeout;
        setStatus(current, TaskStatus.waiting);
        current.wake = operation;
        ++pending;
    }

    /// The binding has prepared the operation. The task of one that is answered already continues in this
    /// step, in its turn.
    private void opened(Pending operation)
    {
        import std.algorithm : min;

        operation.opened();
        if (channel.claim(operation))
            queue(current);
        else
            expiry = min(expiry, operation.await());
    }

    private void withdraw(Pending operation)
    {
        current.wake = Proceed();
        abandon(operation, CancelReason.cancelled);
        setStatus(current, TaskStatus.running);
    }

    private void endPending()
    {
        if (!--pending)
            expiry = MonoTime.max;
    }

    /// No task waits for this operation anymore.
    private void abandon(Pending operation, CancelReason reason)
    {
        endPending();
        if (!operation.abandon(reason))
            return;
        ++orphans;
        auto observer = operation.takeObserver();
        announce(observer, reason);
    }

    // Signals.

    private long subscribe(Origin origin)
    {
        requireMutation();
        require(subscriptions.length < maxConnections, Failure.limit, "Connection limit");
        require(!modules.initializing, Failure.runtime,
                "Subscriptions unavailable during module initialization");
        Context owner = current ? current.context : root;
        require(owner.alive, Failure.runtime, "Closed subscription owner");

        auto subscription = new Subscription;
        subscription.id = identity(nextConnection);
        subscription.owner = owner;
        subscription.origin = origin;

        subscriptions[subscription.id] = subscription;
        owner.subscriptions.add(subscription);
        if (origin)
            origin.listeners.add(subscription);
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
        if (subscription.origin)
            subscription.origin.listeners.remove(subscription);
        subscriptions.remove(subscription.id);
        subscription.owner.subscriptions.remove(subscription);
        subscription.owner.settle();
    }

    /// Take a listener out of its signal on the Luau side.
    private void disown(Subscription subscription)
    {
        machine.sheltered({ detachListener.call(subscription.id); });
    }

    private struct Dispatch
    {
        size_t limit;
        Task[] listeners;
    }

    private Suspended armSignal(Table list, bool ended, Nullable!double timeout)
    {
        requireSuspendable();
        if (ended)
            throw new LuauException(Failure.invalidReference, "Signal closed", "closed");

        auto id = identity(nextWait);
        Table retained = list.retain();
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
        list.set(id, true);
        scope (failure)
            list.remove(id);

        setStatus(current, TaskStatus.waiting);
        current.waitList = retained;
        current.waitId = id;
        waiters[id] = current;
        return Suspended();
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
            machine.sheltered({ task.waitList.remove(id); }); // private table, raw deletion
    }

    private void admitEvents(long[] ids, long[] pendingIds, Table payload)
    {
        requireMutation();
        require(!modules.initializing, Failure.runtime, "Invalid signal admission");
        require(!dispatch || ids.length <= dispatch.limit, Failure.limit, "Listener batch limit");
        require(ids.length <= maxTasks - tasks.length, Failure.limit, "Signal queue limit");
        require(ids.length <= maxQueuedEvents - queuedEvents
                && pendingIds.length <= maxQueuedEvents - queuedEvents - ids.length,
                Failure.limit, "Queued event limit");

        Task[] batch, waiting;
        batch.reserve(ids.length);
        ready.reserve(ready.length + ids.length + pendingIds.length);
        auto job = new Job(payload.retain()).share();
        scope (exit)
            job.release();
        scope (failure)
        {
            foreach (task; batch)
                finish(task, TaskStatus.cancelled);
            compact();
        }

        foreach (id; pendingIds)
        {
            if (auto waiter = id in waiters)
                waiting ~= *waiter;
        }
        foreach (id; ids)
            batch ~= admitListener(id, job);
        // Nothing fails from here on.
        foreach (task; waiting)
            deliverEvent(task, job);

        if (dispatch)
            dispatch.listeners = batch;
        if (waiting.length)
            maintain();
    }

    /// Queue the task that calls one listener.
    private Task admitListener(long id, Job job)
    {
        Subscription subscription = subscriptions.get(id, null);
        require(subscription && subscription.owner.alive, Failure.runtime, "Closed subscription");

        auto task = enqueue(job, subscription.owner);
        task.wake = Proceed(id);
        task.subscription = subscription;
        subscription.jobs.add(task);
        task.eventQueued = true;
        ++queuedEvents;
        return task;
    }

    /// End a wait with the arguments of an event.
    private void deliverEvent(Task task, Job job)
    {
        detach(task, false);
        releaseTimer(task);
        task.eventQueued = true;
        ++queuedEvents;
        task.wake = job.share();
        queue(task);
    }

    /// Fail one wait of a signal that closes. They come in any order and run in the order of arrival.
    private void closeWait(long id, bool first)
    {
        if (first)
        {
            maintain();
            closingFrom = ready.length;
        }

        auto slot = id in waiters;
        if (!slot)
            return;
        Task task = *slot;
        detach(task, false);
        releaseTimer(task);
        task.wake = WaitFailure.signalClosed;
        queue(task);
        for (auto at = ready.length - 1; at > closingFrom && ready[at - 1].sequence > task.sequence;
                --at)
        {
            ready[at] = ready[at - 1];
            ready[at - 1] = task;
        }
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
        auto runtime = subscription.owner.runtime;
        runtime.disown(subscription);
        runtime.unsubscribe(subscription);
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
    private bool collectible, observed;
    /// Counts the observers handed out after the previous one was collected.
    private uint generation;
    private void delegate() nothrow terminal;
    private this(Context owner, Table source)
    {
        context = owner;
        this.source = source;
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
        Subscription subscription = rt.subscriptions[rt.nextConnection];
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
        auto rt = owner;
        observed = true;
        Nullable!Table current = rt.observeSource.call!(Nullable!Table)(source, collectible);
        if (!current.isNull)
            return current.get;
        immutable issue = ++generation;
        auto token = rt.machine.bindWatched(delegate void() {}, true, () nothrow{
            lost(issue);
        });
        scope (exit)
            token.release();
        return rt.observeSource.call!Table(source, collectible, token);
    }

    /// The observer with this number is out of reach. A newer one can exist by now.
    private void lost(uint issue) nothrow
    {
        if (context)
            context.runtime.cleanup ~= () {
            if (context && generation == issue)
                dispose();
        };
    }

    /// Close this signal once the garbage collector finds that no script holds its observer, one of
    /// its functions, a connected listener or a wait. Listeners of the host count too. Ask for it
    /// before the first observer, and create a new signal when a script needs one again.
    void closeWhenAbandoned()
    {
        owner();
        require(!observed, Failure.runtime, "The signal was observed already");
        collectible = true;
    }

    /// A single bookkeeping notification at the end of this signal, whatever caused it. No VM calls
    /// or scheduling.
    void onClose(void delegate() nothrow mark)
    {
        owner();
        require(mark && !terminal, Failure.runtime, "Observed signal");
        terminal = mark;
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
            rt.machine.sheltered({ rt.closeSource.call(source); });
        source.release();
        source = Table.init;
        context.sources.remove(this);
        rt.announce(terminal);
        context.settle();
        context = null;
    }
}

// Keep library tests separate from consumer test builds.
version (MeykolauTests)  : import core.thread : Thread;

@ScriptClass(Ownership.hostOwned) private class Probe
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
    auto root = ctx.start(q{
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
    }, "ordering");
    auto first = rt.step(10, 10);
    enforce(root.status == TaskStatus.waiting, root.diagnostic.message);
    enforce(first.resumed == 2 && first.nextWake.get == 11);
    rt.step(10.5, 10);
    rt.step(11, 10);
    enforce(root.status == TaskStatus.completed, root.diagnostic.message);
    auto invalid = rt.context.start("coroutine.yield()", "yield");
    rt.step(12, 2);
    enforce(invalid.status == TaskStatus.failed);
    auto sleeper = ctx.start("task.wait(100)", "sleeper");
    rt.step(12, 2);
    ctx.close();
    enforce(sleeper.status == TaskStatus.cancelled && rt.step(12, 1).pending == 0);
    assertThrown!LuauException(rt.step(11, 1));
}

private Thread[] workers;
private void worker(Completion!int sink, int value)
{
    void complete()
    {
        if (value < 0)
            sink.fail("worker failure");
        else
            sink.succeed(value + 1);
    }

    sink.start({ workers ~= new Thread(&complete).start(); });
}

private void joinWorkers()
{
    foreach (Thread thread; workers)
        thread.join();
    workers = null;
}

private Completion!int delayedToken;
private void delayed(Completion!int sink)
{
    sink.start({ delayedToken = sink; });
}

unittest
{
    import std.exception : enforce;
    import core.time : msecs;

    auto rt = new Runtime;
    scope (exit)
    {
        rt.close();
        joinWorkers();
    }
    rt.vm.registerFunction!worker("worker");
    rt.vm.registerFunction!delayed("delayed");
    auto task = rt.context.start(q{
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
    auto task = rt.context.start(q{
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
    auto task = rt.context.start(q{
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
    auto task = rt.context.start(q{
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
    gauge.changed = rt.context.newSignal!int();
    scope (exit)
        gauge.changed.close();
    int count;
    auto connection = gauge.changed.connect((int n) { count += n; });
    scope (exit)
        connection.disconnect();
    rt.vm.setGlobal("gauge", gauge);
    auto task = rt.context.start(q{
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
    Table aliasRef = nested.references.keep(table);
    table.release();
    auto root = nested.start(q{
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
    }, "@project/quota.luau");
    auto tick = rt.step(0, 1);
    enforce(tick.resumed == 1 && tick.ready == 2 && tick.budgetExhausted);
    enforce(root.status == TaskStatus.failed && errors == 1);
    rt.step(1, 8);
    enforce(errors == 2 && rt.stats.failed == 2 && rt.stats.pendingOperations == 0);
    ctx.close();
    enforce(rt.stats.connections == 0);
    assertThrown!LuauException(aliasRef.contains("gone"));
    auto timer = rt.context.start("task.wait(1000)", "timer");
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
    rt.vm.registerFunction("attempt", () { attempts++; });
    rt.addModule("@project/count.luau", "attempt(); return nil");
    rt.addModule("@project/many.luau", "return 1,2");
    rt.addModule("@project/zero.luau", "return");
    auto task = rt.context.start(q{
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
    rt.vm.registerFunction!immediate("immediate");
    rt.addModule("@project/check.luau", q{
        for _, fn in {task.spawn, task.defer} do
            assert(not pcall(fn, function() error("orphan") end))
        end
        assert(not pcall(task.delay, 1, function() end))
        assert(not pcall(task.wait))
        assert(not pcall(immediate, 0))
        return function(n) return immediate(n) end
    });
    auto task = rt.context.start(q{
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
        auto entry = ctx.start(q{
            local s = require("@std/signal").new()
            local count = 0
            for i=1,10 do s.event:once(function() count += 1 end) end
            s:emit()
            task.wait()
            assert(count == 10)
            s:close()
        }, "@project/lifetime.luau");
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
    rt.vm.registerFunction("probe", () {
        assertThrown!LuauException(rt.vm.close());
        assertThrown!LuauException(rt.close());
        assertThrown!LuauException(rt.step(1, 1));
        assertThrown!LuauException(rt.context.start("return", "nested"));
    });
    rt.vm.execute("probe()", "synchronous.luau");
    auto task = rt.context.start("probe(); task.wait()", "managed.luau");
    rt.step(0, 1);
    rt.step(1, 1);
    enforce(task.status == TaskStatus.completed && rt.vm.phase == Phase.running);
    assertThrown!LuauException(rt.vm.close());
}

private Completion!string mailboxTest;
private void hold(Completion!string sink)
{
    sink.start({ mailboxTest = sink; });
}

unittest
{
    import std.exception : enforce, assertThrown;

    foreach (iteration; 0 .. 12)
    {
        RuntimeOptions options;
        options.maxPending = 1;
        options.completionBytes = string.sizeof + 4;
        auto rt = new Runtime(options);
        scope (exit)
            rt.close();
        rt.vm.registerFunction!hold("hold");
        rt.addModule("@project/catalog.luau", "return {name='cached'}");
        auto child = rt.context.child();
        auto table = rt.vm.newTable();
        Table saved = child.references.keep(table);
        table.release();
        auto waiting = child.start("assert(require('./catalog').name == 'cached'); hold()",
                "@project/main.luau");
        rt.step(0, 1);
        auto sink = mailboxTest;
        mailboxTest = null;
        enforce(sink !is null && rt.stats.pendingOperations == 1);
        auto queue = child.start(q{
            local signal = require("@std/signal").new()
            signal.event:connect(function() task.wait(100) end)
            signal:emit()
            assert(not pcall(hold))
            task.wait(100)
        }, "@project/queue.luau");
        rt.step(0, 1);
        enforce(rt.stats.ready == 1 && rt.stats.connections == 1);

        if (iteration % 2 == 0)
        {
            enforce(sink.succeed("1234") && rt.stats.queuedBytes == options.completionBytes);
            child.close();
            enforce(rt.stats.queuedBytes == 0 && rt.stats.peakQueuedBytes == options
                    .completionBytes);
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
    auto job = ctx.start(q{
        local function spawn()
            task.spawn(spawn)
        end
        for _, seconds in {-1, 0/0, math.huge} do assert(not pcall(task.delay, seconds, spawn)) end
        local cancelled = task.delay(1, function() error("cancelled timer ran") end)
        task.cancel(cancelled)
        task.cancel(cancelled)
        spawn()
    }, "recursive");
    auto report = rt.step(0, 24);
    enforce(job.status == TaskStatus.completed && report.resumed == 24
            && report.budgetExhausted && report.ready == 1);
    ctx.close();
    enforce(rt.step(1, 2).pending == 0 && rt.stats.timers == 0);
    auto overflow = rt.context.start("assert(not pcall(task.wait, 1.7e308))", "overflow");
    rt.step(1.7e308, 1);
    enforce(overflow.status == TaskStatus.completed, overflow.diagnostic.message);
}

unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    auto task = rt.context.start(q{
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
    auto task = rt.context.start(q{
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
        rt.vm.registerFunction!hold("hold");
        rt.addModule("@project/mod.luau", "local t=table.create(64,'x'); return t");
        auto ctx = rt.context.child();
        auto task = ctx.start(q{
            local m = require("./mod")
            assert(m[64] == "x")
            local s = require("@std/signal").new()
            local hits = 0
            for i=1,5 do s.event:once(function() hits += 1 end) end
            s:emit()
            assert(hold() == "done")
            assert(hits == 5)
            s:close()
        }, "@project/entry.luau");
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
    Signal!Gauge notices = rt.context.newSignal!Gauge();
    scope (exit)
        notices.close();
    rt.vm.registerFunction("watch", () { return notices; });
    rt.vm.setGlobal("gauge", gauge);
    auto task = rt.context.start(q{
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
    auto cancelled = rt.context.start(q{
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
        rt.vm.registerFunction!hold("hold");
        auto task = rt.context.start("hold()", "late.luau");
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
    rt.vm.registerFunction!hold("hold");
    rt.vm.registerFunction("privateError", delegate void() {
        throw new Exception("/private/secret");
    });

    rt.vm.registerFunction("deny", delegate void() {
        throw new LuauException(Failure.permission, "Denied");
    });
    rt.vm.registerFunction("expectInt", delegate int(int n) { return n; });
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
        auto task = ctx.start(script, "@project/problem.luau");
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

    assertThrown!LuauException(rt.vm.registerFunction!hold("late"));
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
    auto job = nested.start("task.wait(20)", "@project/wait.luau");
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
    rt.vm.registerFunction!hold("hold");
    rt.addModule("@project/dir/item.luau", "return false");
    rt.addAlias("data", "@project/dir");
    Random rng = Random(32777);

    foreach (iteration; 0 .. 80)
    {
        auto path = "@data/";
        foreach (i; 0 .. uniform(0, 6, rng))
            path ~= uniform(0, 2, rng) ? "./" : "x/../";
        auto task = rt.context.start("assert(require('" ~ path ~ "item') == false); hold()",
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
        auto task = rt.context.start("require('./broken')", "@project/entry.luau");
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
        Signal!int signal = ctx.newSignal!int();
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

    auto job = rt.context.start(q{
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
    rt.vm.registerFunction("work", () { ++called; Worker.sleep(20.msecs); });
    auto first = rt.context.start("work()", "first");
    auto second = rt.context.start("work()", "second");
    auto third = rt.context.start("work()", "third");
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
    rt.context.start("work()", "alone");
    auto alone = rt.step(0, StepBudget(8, 15.msecs));
    enforce(alone.resumed == 1 && !alone.pending && !alone.budgetExhausted);
    auto ctx = rt.context.child();
    Signal!int signal = ctx.newSignal!int();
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
    foreach (string text; files)
        enforce(!text.canFind("uniquePrivateMarker"));
    auto job = rt.context.start(q{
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
    Signal!int source = owner.newSignal!int();
    auto observer = source.observer();
    scope (exit)
        observer.release();
    auto watch = rt.vm.bind(() => observer);
    scope (exit)
        watch.release();
    rt.vm.install("watch", watch);
    auto waiter = rt.context.start(q{
        local event = watch()
        assert(rawequal(event,watch()) and event.close == nil and event.emit == nil)
        assert(not pcall(rawset,event,"close",function() end))
        local ok,msg = pcall(function() event:wait(90) end)
        assert(not ok and string.find(tostring(msg),"Signal closed",1,true))
    }, "observer");
    rt.step(0, 1);
    enforce(rt.stats.waiters == 1);
    Signal!int other = rt.context.newSignal!int();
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
    foreach (ref Table t; full)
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
    rt.vm.registerFunction("slow", delegate void() { Worker.sleep(50.msecs); });
    rt.addModule("@project/slow.luau", "slow(); return 5");
    auto first = rt.context.start("pcall(require, './slow')", "@project/entry.luau");
    auto later = rt.context.start("return 4", "next");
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
    limits.modules.dependencyDepth = 1;
    limits.compile.maxSourceBytes = 1000;
    auto rt = new Runtime(limits);
    scope (exit)
        rt.close();
    rt.addAlias("pkg", "@project");

    rt.addModule("@project/two.luau", "return false");
    rt.addModule("@project/one.luau", "return require('./two')");
    try
    {
        rt.addModule("@project/huge.luau", (new char[1001]).idup);
        enforce(false);
    }
    catch (LuauException e)
    {
        enforce(e.diagnostic.kind == Failure.limit);
    }

    auto task = rt.context.start(q{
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
    Signal!int source = rt.context.newSignal!int();
    auto observer = source.observer();
    scope (exit)
        observer.release();
    auto watch = rt.vm.bind(() => observer);
    scope (exit)
        watch.release();
    rt.vm.install("watch", watch);
    auto conn = source.connect((int value) {});
    Task caller, waiting;
    rt.vm.registerFunction("retire", () {
        caller.cancellation.request();
        waiting.cancel();
        conn.disconnect();
        source.close();
    });

    waiting = rt.context.start("watch():wait(100)", "waiting");
    caller = rt.context.start("retire()", "caller");
    auto third = rt.context.start("return 7", "third");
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
    r.vm.registerFunction("record", (int n) { calls += n; });
    Function entry = r.vm.execute!Function("return function(a,empty,b) assert(empty==nil); record(a+b); task.spawn(function() task.wait(5); record(100) end); error('entry failed') end",
            "entry");
    scope (exit)
        entry.release();
    auto task = ctx.schedule(entry, 2, Value(null), 3);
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
    auto task = rt.context.start("return require('./subscription')", "@project/entry.luau");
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
    auto task = rt.context.start(q{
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
    OwnedProbe probe = child.objects.adopt(new OwnedProbe);
    vm.setGlobal("probe", probe);
    int effects, retired, signals;
    vm.registerFunction("touch", () { ++effects; });
    vm.registerFunction(Declaration.function_("manualEffect", apiType!bool), (c) {
        ++effects;
        c.append(true);
    });
    vm.registerFunction("acquire", delegate void() {
        rt.executingTask.own({
            ++retired;
            throw new Exception("native cleanup failure");
        });
    });

    rt.addModule("@project/unused.luau", "return 25");
    auto waiting = child.start("acquire(); task.wait(60)", "holding");
    waiting.onFinish((status) nothrow{
        if (status == TaskStatus.cancelled)
            ++signals;
    });

    rt.step(0, 1);
    Function approve = vm.execute!Function(
            "return function() return probe:read()==7 end", "query");
    scope (exit)
        approve.release();
    enforce(rt.decide(approve));
    foreach (body; [
        "touch()", "manualEffect()", "probe:reset()", "probe.value = 9",
        "require('@project/unused')"
    ])
    {
        Function f = vm.execute!Function(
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
    Signal!int conn = child.newSignal!int();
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
    enforce(rt.cleanupFailures == 4 && !rt.stats.tasks && rt.stats.contexts == 1);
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
    auto wake = new WakeSignal;
    options.wake = &wake.notify;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    import std.exception : assertThrown;

    assertThrown!LuauException(wake.wait(-1.msecs));
    auto token = rt.context.start("task.wait(10)", "waiter").cancellation;
    rt.step(0, 1);
    auto gate = new Barrier(2);
    auto worker = new Worker({ gate.wait(); token.request(); });
    worker.start();
    gate.wait();
    enforce(wake.wait(2000.msecs));
    worker.join();
    rt.step(0, 1);
    enforce(!rt.stats.tasks && !rt.hasImmediateWork);
    auto mailbox = new Mailbox(100, new Waker(options.wake));
    auto a = new Completion!int(mailbox);
    auto b = new Completion!int(mailbox);
    enforce(a.succeed(1) && b.succeed(2) && !a.succeed(1));
    enforce(wake.wait(10.msecs) && !wake.wait(1.msecs));
    enforce(mailbox.pop() is a && mailbox.pop() is b);

    // Publish into a queue being drained, then across the empty transition.
    auto c = new Completion!int(mailbox);
    auto d = new Completion!int(mailbox);
    auto e = new Completion!int(mailbox);
    enforce(c.succeed(3) && wake.wait(10.msecs));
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
    enforce(mailbox.pop() is c && mailbox.pop() is d && !wake.wait(1.msecs));
    gate.wait();
    enforce(wake.wait(2000.msecs) && mailbox.pop() is e);
    sender.join();
    auto pending = new Completion!int(mailbox);
    mailbox.detach();
    enforce(!pending.succeed(3) && !wake.wait(1.msecs));
}

unittest
{
    import std.exception : enforce, assertThrown;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    Signal!int s = rt.context.newSignal!int();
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
    foreach (int i; 0 .. 40)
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
    import std.exception : enforce;

    RuntimeOptions options;
    auto wake = new WakeSignal;
    options.wake = &wake.notify;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    Task[] sleepers;
    foreach (_; 0 .. 200)
        sleepers ~= rt.context.start("task.wait(1000)", "sleeper");
    rt.step(0, 1000);
    enforce(rt.stats.waitingTasks == 200 && !rt.hasImmediateWork);
    sleepers[0].cancel();
    enforce(sleepers[0].status == TaskStatus.cancelled && !rt.hasImmediateWork
            && !wake.wait(0.msecs));
    auto tokens = [
        sleepers[0].cancellation, sleepers[7].cancellation,
        sleepers[9].cancellation, sleepers[7].cancellation
    ];
    Thread[] workers;
    foreach (Cancellation token; tokens)
        workers ~= (Cancellation token) { return new Thread({ token.request(); }); }(token);
    foreach (Thread worker; workers)
        worker.start();
    foreach (Thread worker; workers)
        worker.join();
    enforce(wake.wait(2000.msecs) && rt.hasImmediateWork);

    // The owner can retire a task before the queued request is read.
    sleepers[9].cancel();
    rt.step(1, 1000);
    enforce(!rt.hasImmediateWork && rt.stats.cancelled == 3 && rt.stats.waitingTasks == 197);
    enforce(sleepers[7].status == TaskStatus.cancelled && sleepers[8].status == TaskStatus.waiting);

    // A request that comes after the end does not rewrite the outcome.
    auto brief = rt.context.start("", "brief");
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
    rt.vm.registerFunction("pause", delegate void() { Thread.sleep(10.msecs); });
    auto endless = rt.context.start("while true do end", "endless");
    auto next = rt.context.start(
            "local n = 0 for i = 1, 100 do n += i end assert(n == 5050)", "next");
    immutable start = MonoTime.currTime;
    rt.step(0, StepBudget(8, 500.msecs, 5.msecs));
    enforce(MonoTime.currTime - start < 400.msecs);
    enforce(endless.status == TaskStatus.failed && endless.diagnostic.kind == Failure.timeout);
    enforce(next.status == TaskStatus.completed, next.diagnostic.message);
    // The tighter limit belongs to that step alone.
    enforce(rt.vm.execute!int("pause() for i = 1, 100 do end return 1", "host") == 1);
    // A limit that no script can meet fails the task and spares the runtime.
    auto owner = rt.context.child();
    Signal!int signal = owner.newSignal!int();
    signal.connect((int) {});
    auto hopeless = owner.start("task.wait()", "hopeless");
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
    {
        rt.close();
        joinWorkers();
    }
    rt.vm.registerFunction!(worker)("work");
    rt.nextId = rt.nextContext = rt.nextWait = rt.nextConnection = uint.max;
    auto owner = rt.context.child();
    Signal!int signal = owner.newSignal!int();
    int received;
    auto connection = signal.connect((int value) { received += value; });
    rt.vm.setGlobal("limit", 3);
    auto main = owner.start(q{
        local child = task.spawn(function() task.wait(1) end)
        local doomed = task.delay(50, function() error("ran") end)
        task.cancel(doomed)
        assert(task.join(child) == "completed" and doomed.status == "cancelled")
        assert(work(limit) == 4)
    }, "wide");
    signal.emit(5);

    foreach (time; 0 .. 2000)
    {
        rt.step(time, 100);
        if (main.status == TaskStatus.completed || main.status == TaskStatus.failed)
            break;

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
    enforce(causes == ["disk full"] && rt.cleanupFailures == 1);
}

// Every failure names its source and line, wherever the entry or one of its modules breaks.
unittest
{
    import std.exception : collectException, enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.addModule("@project/broken.luau", "local a = 1\nlocal b = = 2");
    LuauException direct = collectException!LuauException(
            rt.context.start("\nlocal = 1", "@project/entry.luau"));
    enforce(direct.diagnostic.source == "@project/entry.luau" && direct.diagnostic.line == 2);
    enforce(direct.msg.length > 23 && direct.msg[0 .. 23] == "@project/entry.luau:2: ", direct.msg);
    auto importer = rt.context.start("return require('./broken')", "@project/importer.luau");
    auto thrower = rt.context.start("\n\nerror({ code = 1 })", "@project/thrower.luau");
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
    giver.start(q{
        local shared = require("@project/shared")
        function shared.act()
            task.spawn(function() task.wait(100) end)
            require("@std/signal").new().event:connect(function() end)
            return pcall(function() return probe.value end)
        end
        assert(shared.act())
    }, "@project/giver.luau");
    rt.step(0, 8);
    enforce(giver.tasks.length == 1 && giver.subscriptions.length == 1);
    giver.close();
    auto task = taker.start(q{
        local shared = require("@project/shared")
        assert(not shared.act())
    }, "@project/taker.luau");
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
    rt.vm.registerFunction("note", (string name) { order ~= name; });
    auto main = rt.context.start(q{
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
            Context context = pick(contexts);
            immutable usable = context.alive;
            final switch (uniform(0, 10, random))
            {
            case 0:
                if (usable)
                    contexts ~= context.child();
                break;
            case 1:
                if (usable)
                    started ~= context.start("task.wait(3) task.spawn(function() task.wait(2) end)",
                            "a");
                break;
            case 2:
                if (usable)
                    started ~= context.start("local t = task.delay(4, function() end) task.join(t)",
                            "b");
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
                    signals ~= context.newSignal!int();
                break;
            case 5:
                if (signals.length && pick(signals).context)
                    if (Signal!int signal = pick(signals))
                        if (signal.context)
                            connections ~= signal.connect((int) {});
                break;
            case 6:
                foreach (Signal!int signal; signals)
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
            foreach (Task task; rt.tasks)
                enforce(task.runtime is rt && task.context.alive || task.context.retiring);
            size_t owned, live;

            foreach (Context each; contexts ~ rt.context)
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
    rt.vm.registerFunction("pause", delegate void() {
        if (slow)
            Thread.sleep(20.msecs);
    });
    rt.addModule("@project/slow.luau", "pause() return 7");
    rt.addModule("@project/broken.luau", "error('defect')");
    auto hurried = rt.context.start("return require('./slow')", "@project/hurried.luau");
    rt.step(0, StepBudget(4, 1000.msecs, 5.msecs));
    enforce(hurried.diagnostic.kind == Failure.timeout && !rt.stats.failedModules);
    slow = false;
    auto patient = rt.context.start("assert(require('./slow') == 7) assert(not pcall(require, './broken'))",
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
    auto entry = rt.context.start(
            "assert(select('#', ...) == 0) assert(task.wait(2) == 2)", "entry");
    auto count = rt.vm.execute!Function(
            "return function(...) assert(select('#', ...) == 0) end", "scheduled");
    auto scheduled = rt.context.schedule(count);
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
        sink.start({ latest = sink; });
    }

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.vm.registerFunction!begin("begin");
    rt.vm.setGlobal("expected", 255);
    auto task = rt.context.start(q{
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
            Function grow = pad.call!Function();
            grow.call(padding * 5);
            int opened, disposed;
            immutable start = rt.vm.stats.growthAttempts;
            rt.vm.failGrowth(start + ordinal);
            collectException!LuauException({
                auto owner = rt.context.child();
                owner.own(() { ++disposed; });
                ++opened;
                Signal!int signal = owner.newSignal!int();
                auto listener = signal.connect((int) {});
                auto worker = owner.start(q{
                    local source = require("@std/signal").new()
                    source.event:connect(function() task.wait(1) end)
                    local waiter = task.spawn(function() source.event:wait(5) end)
                    task.wait(0)
                    source:emit(string.rep("x", 100))
                    task.join(waiter)
                    task.delay(3, function() end)
                }, "faults");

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
                for (Context child = context.children.newest; child; child = child.siblings.older)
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

// The end of a script, an idle context and a closed context are three different facts.
unittest
{
    import std.exception : assertThrown, enforce;

    RuntimeOptions options;
    options.maxPending = 1;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    rt.vm.registerFunction!hold();
    rt.addModule("@project/handle.luau", "return {}");
    auto source = rt.context.newSignal!int();
    rt.vm.setGlobal("source", source);
    int[string] closes;
    Context open(string name)
    {
        auto context = rt.context.child();
        context.closeWhenIdle();
        context.onClose(() nothrow{
            try
                ++closes[name];
            catch (Exception)
                assert(false);
        });

        return context;
    }

    double now = 0;
    void settle()
    {
        foreach (_; 0 .. 4)
            rt.step(++now, 64);
    }

    // Nothing has started yet, so there is nothing to conclude.
    auto fresh = open("fresh");
    settle();
    enforce(fresh.idle && !fresh.closed);
    auto brief = fresh.start("local x = 1", "brief");
    settle();
    enforce(brief.status == TaskStatus.completed && fresh.closed && closes["fresh"] == 1);

    // A listener keeps the context after its script returned.
    auto listening = open("listening");
    auto script = listening.start(q{
        local connection = source:connect(function() end)
        require("@project/handle").stop = function() connection:disconnect() end
    }, "listening");
    settle();
    enforce(script.status == TaskStatus.completed && !listening.idle && !listening.closed);
    rt.context.start("require('@project/handle').stop()", "stop");
    settle();
    enforce(listening.closed);

    // So does each other thing that can still act.
    auto waiting = open("waiting");
    waiting.start("task.wait(6)", "waiting");
    auto child = open("parent");
    auto inner = child.child();
    inner.start("task.wait(6)", "inner");
    inner.closeWhenIdle();
    auto external = open("external");
    auto operation = external.start("hold()", "external");
    auto owning = open("owning");
    auto resource = owning.own({});
    auto keeping = open("keeping");
    auto table = rt.vm.newTable();
    Table kept = keeping.references.keep(table);
    table.release();
    auto spawning = open("spawning");
    spawning.start("task.delay(6, function() end)", "spawning");
    settle();
    foreach (Context context; [
        waiting, child, inner, external, owning, keeping, spawning
    ])
        enforce(!context.idle && !context.closed);
    enforce(mailboxTest.succeed("done"));
    resource.close();
    kept.release();
    settle();
    enforce(external.closed && owning.closed && keeping.closed);
    settle();
    enforce(waiting.closed && inner.closed && child.closed && spawning.closed);
    enforce(operation.status == TaskStatus.completed);

    // Work that arrives before the safe point keeps the context.
    auto busy = open("busy");
    auto first = busy.own({});
    first.close();
    auto second = busy.own({});
    settle();
    enforce(!busy.closed);
    second.close();
    settle();
    enforce(busy.closed);

    // The question can come after the work, and an explicit end still reports once.
    auto late = rt.context.child();
    late.start("local x = 1", "late");
    settle();
    enforce(late.idle && !late.closed);
    late.closeWhenIdle();
    settle();
    enforce(late.closed);
    auto explicit = open("explicit");
    explicit.close();
    explicit.close();
    enforce(closes["explicit"] == 1 && closes["parent"] == 1);
    assertThrown!LuauException(explicit.onClose(() nothrow{}));
    assertThrown!LuauException(rt.context.closeWhenIdle());
    enforce(rt.stats.contexts == 1);
}

// Signals that a script forgets end with their listeners. One that can still emit does not.
unittest
{
    import std.exception : enforce;

    RuntimeOptions options;
    options.maxConnections = 64;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    int heard;
    rt.vm.registerFunction("heard", (int n) { heard += n; });
    double now = 0;
    void settle()
    {
        foreach (_; 0 .. 4)
        {
            rt.step(++now, 64);
            rt.collect();
        }
    }

    // More signals than the limit. Each listener refers to its own signal.
    auto churn = rt.context.start(q{
        local signal = require("@std/signal")
        for round = 1, 20 do
            for i = 1, 32 do
                local s = signal.new()
                s.event:connect(function() s:emit() end)
            end
            task.wait()
        end
    }, "churn");
    foreach (_; 0 .. 8)
        settle();
    enforce(churn.status == TaskStatus.completed, churn.diagnostic.message);
    enforce(!rt.stats.connections && rt.vm.stats.callbacks < 40);

    auto owner = rt.context.child();
    owner.closeWhenIdle();
    auto script = owner.start(q{
        local signal = require("@std/signal")
        local lost, kept, only = signal.new(), signal.new(), signal.new()
        local connection = lost.event:connect(function() heard(1000) end)
        kept.event:connect(function() heard(1) end)
        only.event:connect(function() heard(10) end)
        local emit = only.emit
        only = nil
        -- An event that was emitted arrives, even if nothing refers to its signal anymore.
        local last = signal.new()
        last.event:connect(function() task.wait(3) heard(100) end)
        last:emit()
        lost, last = nil, nil
        task.wait(12)
        assert(not connection.connected)
        connection:disconnect()
        kept:emit()
        emit(nil)
        task.wait(1)
    }, "forgetful");
    settle();
    settle();
    enforce(heard == 100 && rt.stats.connections == 2);
    settle();
    settle();
    enforce(script.status == TaskStatus.completed, script.diagnostic.message);
    enforce(heard == 111);
    settle();
    enforce(!rt.stats.connections && owner.closed);

    // Nothing refers to the signal while its event still waits in the queue.
    heard = 0;
    rt.context.start(q{
        local last = require("@std/signal").new()
        last.event:connect(heard)
        last:emit(5)
    }, "queued");
    enforce(rt.step(++now, 1).ready == 1);
    foreach (_; 0 .. 3)
    {
        rt.collect();
        rt.step(now, 0);
    }
    enforce(rt.stats.connections == 1);
    settle();
    enforce(heard == 5 && !rt.stats.connections);
}

// A host signal ends when no script can listen anymore.
unittest
{
    import std.exception : assertThrown, enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    Signal!int[string] signals;
    int created, closed;
    rt.vm.registerFunction("get", (string name) {
        if (auto existing = name in signals)
            return *existing;
        Signal!int signal = rt.context.newSignal!int();
        signal.closeWhenAbandoned();
        signal.onClose(() nothrow{ ++closed; signals.remove(name); });
        ++created;
        return signals[name] = signal;
    });

    double now = 0;
    void settle()
    {
        foreach (_; 0 .. 3)
        {
            rt.step(++now, 64);
            rt.collect();
        }
    }

    // The same object while anyone holds it.
    auto script = rt.context.start(q{
        local observer = get("held")
        assert(rawequal(observer, get("held")))
        local connect = get("function").connect
        get("listener"):connect(function() end)
        task.spawn(function() get("waiter"):wait() end)
        get("forgotten")
        task.wait(9)
        connect(nil, function() end):disconnect()
        connect, observer = nil, nil
    }, "observers");
    settle();
    enforce(created == 5 && closed == 1 && "forgotten" !in signals);

    // A listener of the host counts, and an observer can come back while it lives.
    int heard;
    auto connection = signals["listener"].connect((int n) { heard += n; });
    rt.context.start(q{
        local observer = get("listener")
        observer:connect(function() end):disconnect()
    }, "again");
    settle();
    settle();
    enforce(created == 5 && closed == 1);
    signals["waiter"].emit(1);
    signals["listener"].emit(2);
    settle();
    settle();
    enforce(script.status == TaskStatus.completed, script.diagnostic.message);
    enforce(heard == 2 && closed == 4 && signals.length == 1);
    connection.disconnect();

    // The listener of the script belongs to the root context and is still connected.
    settle();
    enforce(signals.length == 1);
    // A listener of the host keeps a signal that a script observed later.
    Signal!int early = rt.context.newSignal!int();
    early.closeWhenAbandoned();
    auto ear = early.connect((int n) { heard += n; });
    early.observer().release();
    settle();
    early.emit(3);
    settle();
    enforce(heard == 5);
    ear.disconnect();
    settle();
    assertThrown!LuauException(early.emit(1));

    // A collection of the host closes what it finds.
    Signal!int left = rt.context.newSignal!int();
    left.closeWhenAbandoned();
    left.observer().release();
    rt.collect();
    assertThrown!LuauException(left.emit(1));

    // A new observer wins against the collection of the previous one.
    Signal!int other = rt.context.newSignal!int();
    other.closeWhenAbandoned();
    other.observer().release();
    rt.vm.collect();
    auto observer = other.observer();
    scope (exit)
        observer.release();
    settle();
    other.emit(1);
    assertThrown!LuauException(other.closeWhenAbandoned());
    Signal!int plain = rt.context.newSignal!int();
    plain.observer().release();
    settle();
    plain.emit(1);
}

// A cancelled operation keeps its place until the worker answers.
unittest
{
    import std.exception : enforce;

    RuntimeOptions options;
    options.maxPending = 2;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    rt.vm.registerFunction!hold();
    rt.vm.registerFunction!broken();
    rt.step(0, 1);
    Completion!string[2] sinks;

    foreach (i, ref Completion!string sink; sinks)
    {
        auto task = rt.context.start("hold()", "held");
        rt.step(0, 1);
        sink = mailboxTest;
        task.cancel();
        enforce(sink.cancelled && rt.stats.abandonedOperations == i + 1);
    }

    enforce(!rt.stats.pendingOperations && !rt.step(0, 1).pendingExternal);
    auto refused = rt.context.start("hold()", "refused");
    rt.step(0, 1);
    enforce(refused.status == TaskStatus.failed && refused.diagnostic.kind == Failure.limit);

    // Each worker frees its place once.
    enforce(!sinks[0].succeed("late") && !sinks[0].fail("again") && rt.hasImmediateWork);
    rt.step(0, 1);
    enforce(rt.stats.abandonedOperations == 1);

    // A start that fails leaves no worker behind.
    rt.context.start("pcall(broken)", "broken");
    rt.step(0, 1);
    enforce(rt.stats.abandonedOperations == 1);
    enforce(!mailboxTest.fail("unused") && rt.stats.abandonedOperations == 1);
    auto admitted = rt.context.start("assert(hold() == 'now')", "admitted");
    rt.step(0, 1);
    enforce(mailboxTest.succeed("now"));
    rt.step(0, 1);
    enforce(admitted.status == TaskStatus.completed, admitted.diagnostic.message);
}

private void broken(Completion!string sink)
{
    mailboxTest = sink;
    throw new Exception("no worker");
}

// The host is called from any thread, and never after `close`.
unittest
{
    import core.atomic : atomicLoad, atomicOp, atomicStore;
    import std.exception : enforce;

    shared int calls, late;
    shared bool closed;
    foreach (_; 0 .. 20)
    {
        atomicStore(calls, 0);
        atomicStore(closed, false);
        RuntimeOptions options;
        options.wake = () nothrow @nogc {
            atomicOp!"+="(calls, 1);
            immutable end = MonoTime.currTime + 200.hnsecs;
            while (MonoTime.currTime < end)
                Thread.yield();
            if (atomicLoad(closed))
                atomicOp!"+="(late, 1);
        };

        auto rt = new Runtime(options);
        Cancellation[] tokens;
        foreach (i; 0 .. 64)
            tokens ~= rt.context.start("task.wait(60)", "sleeper").cancellation;
        auto worker = new Thread({
            foreach (Cancellation token; tokens)
                token.request();
        });

        worker.start();
        // The first request always reports. Close while that call or a later one runs.
        while (!atomicLoad(calls))
            Thread.yield();
        rt.close();
        atomicStore(closed, true);
        worker.join();
    }

    enforce(atomicLoad(late) == 0);
}

// Syntax that the pinned editor accepts also runs, and the reverse.
unittest
{
    import std.exception : assertThrown, enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.addModule("@project/values.luau", `--!strict
export const limit = 3
export local count = 1
count += 1
export function below(n: number): number?
    return if n < limit then n else nil
end
export type Count = number
`);
    auto task = rt.context.start(`
local values = require("@project/values")
assert(values.limit == 3 and values.count == 2 and table.isfrozen(values))
local seen = 0
if local n = values.below(2) then seen += n end
if const n = values.below(9) then seen += 100 elseif local m = values.below(1) then seen += m end
assert(seen == 3 and (if local n = values.below(0) then n + 1 else 9) == 1)
local turn = 0
while local n = values.below(turn) do
    turn += 1
    if n == 1 then continue end
    seen += n
end
assert(turn == 3 and seen == 5)
while const n = values.below(0) do seen += n + 1 break end
assert(seen == 6)
`, "syntax");
    rt.step(0, 1);
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
    foreach (source; ["export const a = 1 return {}", "export { a = 1 }.b"])
        assertThrown!LuauException(compile(source, "refused"));
}

version (unittest)
{
    @ScriptRecord struct Report
    {
        string title;
        immutable(double)[] samples;
        immutable(string[string]) labels;
        Nullable!int total;
    }

    @ScriptClass(Ownership.hostOwned) private final class Archive
    {
        string prefix = "archive:";
        @Expose void load(Completion!string done, string name, int copies = 1)
        {
            import std.array : replicate;

            auto text = (prefix ~ name).replicate(copies);
            done.start({ answers ~= () { done.succeed(text); }; });
        }

        @Expose void find(Completion!int done, string name)
        {
            done.succeed(cast(int) name.length);
        }

        @Expose void find(Completion!int done, double key)
        {
            done.succeed(cast(int) key * 2);
        }
    }

    private enum Mood
    {
        calm,
        busy
    }

    /// Answers that a worker still owes.
    private void delegate()[] answers;

    private void answer()
    {
        auto batch = answers;
        answers = null;
        foreach (reply; batch)
            reply();
    }

    private void report(Completion!Report done)
    {
        import std.exception : assumeUnique;

        string[string] labels = ["unit": "V"];
        auto unique = assumeUnique(labels);
        done.succeed(Report("volts", [1.5, 2.5], unique));
    }

    private void pair(Completion!(Returns!(int, string)) done)
    {
        done.succeed(Returns!(int, string)(4, "four"));
    }

    private void mood(Completion!Mood done)
    {
        done.succeed(Mood.busy);
    }

    private int pauses;
    private void pause(Completion!void done)
    {
        ++pauses;
        done.succeed();
    }

    private void unbounded(Completion!double done)
    {
        done.succeed(double.nan);
    }
}

private struct SuspendingModule
{
static:
    @Expose void twice(Completion!int done, int value)
    {
        done.succeed(value * 2);
    }
}

// Every kind of binding suspends its caller, wherever Luau can yield.
unittest
{
    import std.exception : assertThrown, enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.vm.register!(Mood, Archive)();
    rt.vm.setGlobal("archive", new Archive);
    rt.vm.registerFunction!report();
    rt.vm.registerFunction!pair();
    rt.vm.registerFunction!mood();
    rt.vm.registerFunction!pause();
    rt.vm.registerFunction!unbounded();
    rt.registerModule!SuspendingModule("@native/work");
    rt.vm.registerFunction("negate", delegate(Completion!int done, int value) {
        done.succeed(-value);
    });
    auto contract = Declaration.function_("manual", apiType!string,
            Parameter("text", apiType!string));
    contract.suspends = true;
    rt.vm.registerFunction(contract, (CallContext frame) {
        auto text = frame.argument(0).read!string;
        frame.suspend!string((done) { done.succeed(text ~ "!"); });
    });
    contract.name = "careless";
    contract.parameters = null;
    rt.vm.registerFunction(contract, (CallContext frame) { frame.append("now"); });
    contract.name = "regretful";
    rt.vm.registerFunction(contract, (CallContext frame) {
        frame.suspend!string((done) { done.succeed("lost"); });
        throw new Exception("after the answer");
    });
    contract.name = "idle";
    rt.vm.registerFunction(contract, (CallContext frame) {
        frame.suspend!string(null);
    });
    contract.name = "undeclared";
    contract.suspends = false;
    rt.vm.registerFunction(contract, (CallContext frame) {
        frame.suspend!string((done) { done.succeed("lost"); });
    });
    rt.addModule("@project/early.luau", "return pause()");
    auto task = rt.context.start(q{
        local work = require("@native/work")
        assert(archive:load("a") == "archive:a")
        local ok, twice = pcall(archive.load, archive, "b", 2)
        assert(ok and twice == "archive:barchive:b")
        assert(archive:find("four") == 4 and archive:find(4) == 8)
        assert(work.twice(21) == 42 and negate(3) == -3 and manual("hey") == "hey!")
        local found = report()
        assert(found.title == "volts" and found.samples[2] == 2.5 and found.labels.unit == "V")
        assert(found.total == nil and table.isfrozen(found) and table.isfrozen(found.samples))
        local count, name = pair()
        assert(count == 4 and name == "four" and mood() == "busy")
        assert(select("#", pause()) == 0)
        local seen = 0
        for value in function(_, last) return if last then nil else negate(5) end do
            seen = value
        end
        assert(seen == -5)
        assert(not pcall(unbounded) and not pcall(careless) and not pcall(archive.load, archive))
        assert(not pcall(regretful) and not pcall(undeclared) and not pcall(idle))
        task.wait()
        assert(not pcall(archive.load, archive, "a", 1, "extra"))

        -- Luau cannot yield in these places, so nothing starts.
        assert(not pcall(table.sort, { 3, 2, 1 }, function(a, b) pause() return a < b end))
        local adder = setmetatable({}, { __add = function() return pause() end })
        assert(not pcall(function() return adder + 1 end))
        assert(not pcall(string.gsub, "a", "a", function() pause() end))
        assert(not coroutine.wrap(function() return pcall(pause) end)())
        assert(not pcall(require, "@project/early"))
    }, "kinds");
    foreach (tick; 0 .. 40)
    {
        rt.step(tick, 8);
        answer();
    }
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
    assertThrown!LuauException(rt.vm.execute("pause()", "outside"));
    enforce(!rt.stats.pendingOperations && !rt.stats.abandonedOperations
            && !rt.stats.queuedBytes && !rt.stats.waitingTasks);
    // A refused wait never reached its binding.
    enforce(pauses == 1);

    // The declarations carry the results, and a VM alone cannot suspend.
    import std.algorithm : canFind;

    enforce(rt.vm.api.definitions.canFind(
            "read load: (self: Archive, name: string, copies: number?) -> string"));
    enforce(rt.vm.api.definitions.canFind("declare pair: () -> (number, string)"));
    auto alone = new VM;
    scope (exit)
        alone.close();
    assertThrown!LuauException(alone.registerFunction!pause());
}

// A script can tell failures apart, and the host sees the same code.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.vm.registerFunction("read", delegate(Completion!string done, string key) {
        if (key == "secret")
            throw new LuauException(Failure.permission, "Not yours", "private");
        done.fail("No such key", "missing");
    });
    rt.vm.registerFunction("check", delegate(int value) {});
    rt.vm.registerFunction("crash", delegate() {
        throw new Exception("/private/path");
    });
    auto task = rt.context.start(q{
        local function failure(fn, ...): any
            local ok, reason = pcall(fn, ...)
            assert(not ok and typeof(reason) == "HostError")
            return reason
        end
        local missing = failure(read, "a")
        assert(missing.code == "missing" and missing.message == "No such key")
        assert(tostring(missing) == "No such key")
        assert(failure(read, "secret").code == "private")
        assert(failure(check, "one").code == "argument")
        local crashed = failure(crash)
        assert(crashed.code == "nativeFailure" and crashed.message == "Native callback failed")
        assert(failure(task.wait, -1).code == "argument")
        assert(failure(function() require("@std/signal").new().event:wait(1) end).code == "timeout")
        assert(not pcall(function() return missing.other end))
        assert(not pcall(function() missing.code = "x" end))
        assert(getmetatable(missing) == "protected")
        read("a")
    }, "codes");
    foreach (tick; 0 .. 8)
        rt.step(tick, 8);
    enforce(task.status == TaskStatus.failed && task.diagnostic.code == "missing"
            && task.diagnostic.kind == Failure.asyncOperation, task.diagnostic.message);
    auto plain = rt.context.start("error('text')", "plain");
    rt.step(9, 1);
    enforce(plain.diagnostic.code == "runtime");
}

// Before `start` nothing exists outside. After it the host owes an answer, whatever happens.
unittest
{
    import std.exception : enforce;

    RuntimeOptions options;
    options.maxPending = 1;
    string[] reported;
    options.vm.nativeErrorSink = (Exception ex) { reported ~= ex.msg; };
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    Completion!int sink;
    CancelReason[] stopped;
    bool again;
    rt.vm.registerFunction("work", delegate(Completion!int done, string mode) {
        done.onCancel((reason) nothrow{ stopped ~= reason; });
        sink = done;
        switch (mode)
        {
        case "forget":
            return;
        case "before":
            throw new Exception("before");
        case "launch":
            done.start({ throw new Exception("launch"); });
            return;
        case "recover":
            try
                done.start({ throw new Exception("launch"); });
            catch (Exception)
                done.fail("Offline", "offline");
            return;
        case "after":
            done.start({});
            throw new Exception("after");
        case "twice":
            done.start({});
            try
                done.start({});
            catch (LuauException)
                again = true;
            return;
        default:
            done.start({});
        }
    });

    double now = 0;
    string run(string mode)
    {
        auto task = rt.context.start("work('" ~ mode ~ "')", mode);
        rt.step(++now, 4);
        rt.step(++now, 4);
        return task.status == TaskStatus.failed ? task.diagnostic.code : null;
    }

    // Nothing was running, so each failure gives its place back at once.
    enforce(run("forget") == "nativeFailure" && run("before") == "nativeFailure"
            && run("launch") == "nativeFailure" && run("recover") == "offline");
    enforce(!stopped.length && !rt.stats.abandonedOperations && !sink.succeed(1));
    enforce(reported == ["before", "launch"]);
    // A worker was running, so it is asked to stop and keeps its place until it answers.
    enforce(run("after") == "nativeFailure" && stopped == [
        CancelReason.cancelled
    ]);
    enforce(rt.stats.abandonedOperations == 1 && sink.cancelled == CancelReason.cancelled);
    enforce(run("other") == "limit");
    auto orphan = sink;
    enforce(!orphan.fail("stopped") && rt.hasImmediateWork);
    rt.step(++now, 4);
    enforce(!rt.stats.abandonedOperations && !rt.hasImmediateWork);
    // The end of the runtime is a reason of its own.
    enforce(run("twice") is null && again && sink.cancelled == CancelReason.none);
    rt.close();
    enforce(stopped[$ - 1] == CancelReason.closed && sink.cancelled == CancelReason.closed);
    enforce(!sink.succeed(1));
}

// A time limit ends the wait and not the work. It runs on the real clock, so the test names instants.
unittest
{
    import core.time : hours;
    import std.exception : assertThrown, enforce;

    RuntimeOptions options;
    options.operationTimeout = 5.hours;
    options.maxTimers = 0;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    Completion!int sink;
    CancelReason stopped;
    rt.vm.registerFunction("work", delegate(Completion!int done, int limit) {
        if (limit)
            done.timeout = limit < 0 ? Duration.max : limit.hours;
        done.onCancel((reason) nothrow{ stopped = reason; });
        done.start({ sink = done; });
    });

    auto task = rt.context.start(q{
        local ok, reason = pcall(work, 0)
        assert(not ok and reason.code == "timeout")
        assert(work(2) == 7)
        assert(work(-1) == 8)
        -- The limit on timers holds for the script and never for operations.
        assert(not pcall(task.wait, 1))
    }, "limits");
    immutable before = MonoTime.currTime;
    auto report = rt.step(1, 1);
    immutable due = rt.expiry;
    enforce(due >= before + 5.hours && due <= MonoTime.currTime + 5.hours);
    enforce(report.nextWake.isNull && !rt.stats.timers && !report.budgetExhausted);

    // The clock of the host stands still or jumps, and the wait does not notice.
    foreach (time; [1, 1, 1e6, 1e9])
    {
        report = rt.step(time, 1);
        enforce(!report.resumed && report.nextWake.isNull && rt.expiry == due);
    }

    enforce(rt.expireOperations(due - 1.hnsecs, MonoTime.max) && stopped == CancelReason.none);
    auto late = sink;
    enforce(rt.expireOperations(due, MonoTime.max) && rt.expiry == MonoTime.max);
    enforce(stopped == CancelReason.timedOut && late.cancelled == CancelReason.timedOut);
    rt.step(1e9, 1);
    enforce(rt.expiry < due && !late.succeed(1));
    enforce(rt.stats.pendingOperations == 1 && rt.stats.abandonedOperations == 1);

    // An answer after a jump still counts. The operation after it has no limit.
    enforce(sink.succeed(7) && rt.step(2e9, 1).resumed == 1 && !rt.stats.abandonedOperations);
    enforce(rt.expireOperations(due, MonoTime.max) && rt.pause(2e9) == Duration.max);
    enforce(sink.succeed(8) && rt.step(3e9, 1).resumed == 1);
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
    assertThrown!LuauException(sink.timeout = 1.hours);
}

// A deadline that has passed is work. A stored one that is early costs one step, which corrects it.
unittest
{
    import core.time : hours;
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    Completion!int sink;
    rt.vm.registerFunction("work", delegate(Completion!int done, bool brief) {
        done.timeout = brief ? 1.hnsecs : 1.hours;
        done.start({ sink = done; });
    });
    void pass(MonoTime instant)
    {
        while (MonoTime.currTime <= instant)
        {
        }
    }

    auto task = rt.context.start(q{
        local ok, reason = pcall(work, true)
        assert(not ok and reason.code == "timeout")
        assert(work(true) == 5 and work(false) == 6)
    }, "due");
    rt.step(0, 1);
    pass(rt.expiry);
    enforce(rt.hasImmediateWork && rt.pause(0) == Duration.zero && rt.step(0, 1).resumed == 1);
    enforce(sink.cancelled == CancelReason.none && rt.stats.abandonedOperations == 1);

    // An answer that arrives before the step that would end the wait is delivered.
    pass(rt.expiry);
    enforce(sink.succeed(5) && rt.step(0, 1).resumed == 1);
    // As after an answer in time, once the deadline that it left behind passes.
    enforce(!rt.hasImmediateWork && rt.expiry > MonoTime.currTime);
    rt.expiry = MonoTime.zero;
    enforce(rt.hasImmediateWork);
    auto report = rt.step(0, 1);
    enforce(!report.resumed && rt.expiry > MonoTime.currTime);
    enforce(!rt.hasImmediateWork && sink.cancelled == CancelReason.none);

    // The same holds if the step ran out of time before it read the answer, or before its task ran.
    immutable later = rt.expiry + 1.hours;
    enforce(sink.succeed(6) && rt.expireOperations(later, MonoTime.max));
    enforce(rt.expiry == MonoTime.max && sink.cancelled == CancelReason.none);
    rt.expiry = MonoTime.zero;
    enforce(rt.accept() && rt.expireOperations(later, MonoTime.max));
    enforce(rt.step(0, 1).resumed == 1 && task.status == TaskStatus.completed,
            task.diagnostic.message);
}

// An observer runs while the VM is unavailable, so it cannot end the other waits that are over.
unittest
{
    import core.time : hours;
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    Task[] tasks;
    int refused;
    CancelReason[] reasons;
    rt.vm.registerFunction("work", (Completion!int done) {
        done.timeout = 1.hours;
        done.onCancel((reason) nothrow{
            reasons ~= reason;

            foreach (Task task; tasks)
                try
                    task.cancel();
                catch (Exception)
                    ++refused;
        });

        done.start({});
    });
    auto owner = rt.context.child();
    foreach (_; 0 .. 2)
        tasks ~= owner.start(`local ok, reason = pcall(work) assert(reason.code == "timeout")`,
                "observed");
    rt.step(0, 2);
    enforce(rt.expireOperations(MonoTime.currTime + 2.hours, MonoTime.max));
    enforce(refused == 4 && reasons == [
        CancelReason.timedOut, CancelReason.timedOut
    ]);
    enforce(rt.expiry == MonoTime.max && rt.step(0, 2).resumed == 2);
    foreach (Task task; tasks)
        enforce(task.status == TaskStatus.completed, task.diagnostic.message);
}

// A step without time ends one wait, the oldest, and says that others remain.
unittest
{
    import core.thread : Worker = Thread;
    import core.time : hours;
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    // The observer takes as long as the whole step, so any machine is out of time after it.
    immutable budget = StepBudget(16, 1.msecs);
    int[] ended;
    bool brief = true;
    rt.vm.registerFunction("work", delegate(Completion!int done, int name) {
        done.timeout = brief ? 1.hnsecs : (4 - name).hours;
        done.onCancel((reason) nothrow{
            ended ~= name;
            Worker.sleep(budget.elapsed);
        });
        done.start({});
    });
    foreach (name; ["1", "2", "3"])
        rt.context.start("work(" ~ name ~ ")", "slow");
    rt.step(0, 16);
    while (MonoTime.currTime <= rt.expiry + 1.msecs)
    {
    }
    foreach (count; 1 .. 4)
    {
        immutable stored = rt.expiry;
        enforce(rt.hasImmediateWork);
        immutable report = rt.step(0, budget);
        enforce(ended.length == count && !report.resumed && report.budgetExhausted);
        enforce(count == 3 ? rt.expiry == MonoTime.max : rt.expiry == stored);
    }
    enforce(rt.step(0, 16).resumed == 3 && !rt.stats.tasks && !rt.hasImmediateWork);

    // The oldest is the one that was due first, whatever the order of the tasks.
    ended = null;
    brief = false;
    foreach (name; ["1", "2", "3"])
        rt.context.start("work(" ~ name ~ ")", "slow");
    rt.step(0, 16);
    immutable later = MonoTime.currTime + 9.hours;
    enforce(!rt.expireOperations(later, MonoTime.zero) && ended == [3]);
    enforce(!rt.expireOperations(later, MonoTime.zero) && ended == [3, 2]);
    enforce(rt.expireOperations(later, MonoTime.zero) && ended == [3, 2, 1]);
}

// Without a pending operation no deadline remains, whatever ended the last one.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    Completion!int sink;
    rt.vm.registerFunction("work", (Completion!int done, bool prepared) {
        done.timeout = 1.hnsecs;
        if (!prepared)
            throw new LuauException(Failure.runtime, "Not started");
        sink = done;
        done.start({});
    });
    void rests()
    {
        enforce(!rt.pending && rt.expiry == MonoTime.max);
        enforce(!rt.hasImmediateWork && rt.pause(0) == Duration.max);
    }

    // The task is cancelled between two steps, so no step sees the end of its operation.
    auto task = rt.context.start("work(true)", "cancelled");
    rt.step(0, 1);
    enforce(rt.expiry != MonoTime.max);
    task.cancel();
    rests();
    enforce(!sink.succeed(1));
    rt.step(0, 1);

    auto owner = rt.context.child();
    owner.start("work(true)", "closed");
    rt.step(0, 1);
    owner.close();
    rests();
    enforce(!sink.succeed(1));
    rt.step(0, 1);

    rt.context.start("work(true)", "answered");
    rt.step(0, 1);
    enforce(sink.succeed(1));
    rt.step(0, 1);
    rests();

    rt.context.start("pcall(work, false)", "refused");
    rt.step(0, 1);
    rests();
}

// The host sleeps until the first timer or time limit, on whichever clock it runs.
unittest
{
    import core.time : hours;
    import std.exception : assertThrown, enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    Completion!int sink;
    rt.vm.registerFunction("work", (Completion!int done) {
        done.timeout = 2.hours;
        done.start({ sink = done; });
    });
    enforce(rt.pause(0) == Duration.max);
    auto sleeper = rt.context.start("task.wait(10)", "sleeper");
    enforce(rt.pause(0) == Duration.zero);
    rt.step(5, 8);
    enforce(rt.pause(5) == 10_000.msecs && rt.pause(5.0004) == 10_000.msecs);
    enforce(rt.pause(14.9999) == 1.msecs);
    enforce(rt.pause(15) == Duration.zero && rt.pause(90) == Duration.zero);
    foreach (time; [4.0, double.nan, double.infinity])
        assertThrown!LuauException(rt.pause(time));

    // The time limit of an operation does not move with the clock of the host.
    auto worker = rt.context.start("work()", "worker");
    rt.step(5, 8);
    enforce(rt.pause(5) == 10_000.msecs);
    sleeper.cancel();
    immutable left = rt.pause(5);
    enforce(left > 1.hours && left <= 2.hours && rt.pause(1e9) <= left);
    immutable before = MonoTime.currTime;
    rt.expiry = before + 1.hours + 1.hnsecs;
    // Rounded up, a sleep of this length ends after the limit.
    immutable rounded = rt.pause(5);
    enforce(rounded.total!"hnsecs" % 10_000 == 0 && MonoTime.currTime + rounded >= rt.expiry);
    enforce(sink.succeed(1) && rt.pause(5) == Duration.zero);
    rt.step(5, 8);
    enforce(worker.status == TaskStatus.completed && rt.pause(5) == Duration.max);

    // Close to the end of the range, a clock added to the pause would overflow.
    foreach (time; ["1e300", "9.2e11"])
    {
        auto forever = rt.context.start("task.wait(" ~ time ~ ")", "forever");
        rt.step(5, 8);
        enforce(rt.pause(5) == Duration.max);
        forever.cancel();
    }
}

// The Luau libraries report misuse like the rest of the host, without naming their own files.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    auto hosted = rt.context.newSignal!int();
    rt.vm.setGlobal("hosted", hosted);
    auto task = rt.context.start(q{
        local signals = require("@std/signal")
        local function refused(code, message, fn, ...)
            local ok, reason = pcall(fn, ...)
            assert(not ok and typeof(reason) == "HostError", tostring(reason))
            assert(reason.code == code and reason.message == message, tostring(reason))
        end
        local source = signals.new()
        local connection = source.event:connect(function() end)
        refused("argument", "Expected listener function", source.event.connect, source.event, 3)
        refused("argument", "Expected listener function", hosted.once, hosted, nil)
        refused("argument", "Unknown connection member", function() return connection.missing end)
        source:close()
        refused("closed", "Signal closed", source.event.connect, source.event, print)
        refused("closed", "Signal closed", source.emit, source)
        refused("closed", "Signal closed", source.event.wait, source.event)
        refused("argument", "Expected task function", task.spawn, 3)
        refused("argument", "Expected task function", task.delay, 1)
        refused("argument", "Invalid task handle", task.cancel, {})
        refused("argument", "Invalid task handle", task.join, nil)
        refused("argument", "Expected number", task.delay, "soon", print)
        local me = coroutine.running()
        task.spawn(function()
            refused("runtime", "Managed coroutine", coroutine.resume, me)
            refused("runtime", "Managed coroutine", coroutine.close, me)
        end)
        task.wait()
        local first
        local second = task.spawn(function()
            task.wait()
            refused("runtime", "Cyclic task join", task.join, first)
        end)
        first = task.spawn(function() assert(task.join(second) == "completed") end)
        assert(task.join(first) == "completed")
    }, "misuse");
    foreach (_; 0 .. 4)
        rt.step(0, 8);
    enforce(task.status == TaskStatus.completed && !rt.stats.failed, task.diagnostic.message);
}

version (unittest)
{
    import std.exception : basicExceptionCtors;

    private class DomainError : Exception
    {
        mixin basicExceptionCtors;
    }

    private final class EmptyError : DomainError
    {
        mixin basicExceptionCtors;
    }

    private final class SpecialError : DomainError
    {
        mixin basicExceptionCtors;
    }

    private final class RefusedError : DomainError
    {
        mixin basicExceptionCtors;
    }

    private final class StorageError : Exception
    {
        mixin basicExceptionCtors;
    }

    private struct FragileCodec
    {
        alias Wire = int;
        static int encode(Fragile value)
        {
            if (value.refusal == 1)
                throw new LuauException(Failure.permission, "Hidden result", "hidden");
            if (value.refusal == 2)
                throw new DomainError("Out of stock");
            if (value.refusal == 3)
                throw new Exception("/private/path");
            return 7;
        }

        static Fragile decode(int)
        {
            return Fragile();
        }
    }

    @ScriptCodec!FragileCodec struct Fragile
    {
        int refusal;
    }

    /// Functions of a module that need the state of the host.
    private class Shelf
    {
        int[string] stock;
        Completion!int waiting;

        @Expose @Query @Description("Counts one product.") int count(string product, int least = 0)
        {
            import std.algorithm : max;

            return max(least, stock.get(product, 0));
        }

        @Expose Value echo(Value value)
        {
            return value;
        }

        @Expose int inspect(Value value)
        {
            return 1;
        }

        @Expose int inspect(Value value, int depth)
        {
            return depth;
        }

        @Expose @ScriptName("add") @Description("Adds a product.\n\nThe amount is one.")
        void put(string product)
        {
            ++stock[product];
        }

        @Expose @ScriptName("add") @Description("Adds several.") void put(string product, int amount)
        {
            if (amount < 0)
                throw new DomainError("Out of stock");
            stock[product] += amount;
        }

        @Expose @Capability("audit") int audit()
        {
            return cast(int) stock.length;
        }

        @Expose void deliver(Completion!int done, string product)
        {
            done.start({ waiting = done; });
        }

        void internal()
        {
        }
    }

    private final class Desk : Shelf
    {
        @Expose @Query string greet()
        {
            return "hello";
        }
    }

    private final class Extra
    {
        @Expose string name()
        {
            return "extra";
        }
    }

    private final class Clash
    {
        @Expose int name()
        {
            return 1;
        }
    }
}

// A module publishes the methods of host objects as plain functions.
unittest
{
    import std.algorithm : canFind;
    import std.exception : assertThrown, enforce;

    foreach (audited; [false, true])
    {
        RuntimeOptions options;
        if (audited)
            options.vm.capabilities = ["audit"];
        auto rt = new Runtime(options);
        scope (exit)
            rt.close();
        auto desk = new Desk, extra = new Extra;
        rt.registerModule("@native/shop", desk, extra);
        immutable stub = rt.vm.api.moduleStub("@native/shop");
        foreach (line; [
            "read count: (product: string, least: number?) -> number,",
            "read echo: (value: unknown) -> unknown,",
            "    --- Counts one product.\n    read count:",
            "    --- Adds a product.\n    ---\n    --- The amount is one.\n    ---\n    --- Adds several.\n"
            ~ "    read add: ((product: string) -> ()) & ((product: string, amount: number) -> ()),",
            "read deliver: (product: string) -> number,",
            "read greet: () -> string,", "read name: () -> string,"
        ])
            enforce(stub.canFind(line), stub);
        enforce(stub.canFind("audit") == audited && !stub.canFind("internal"));
        enforce(rt.vm.api.markdown.canFind("Counts one product."));
        rt.vm.setGlobal("audited", audited);
        auto count = rt.vm.bind((Function fn) => rt.decide(fn), true);
        rt.vm.setGlobal("limit", 3);
        auto task = rt.context.start(q{
            local shop = require("@native/shop")
            shop.add("tea")
            shop.add("tea", 4)
            assert(shop.count("tea") == 5 and shop.count("none", 2) == 2)
            assert(shop.greet() == "hello" and shop.name() == "extra")
            assert(shop.inspect("a") == 1 and shop.inspect(nil) == 1 and shop.inspect(nil, 2) == 2)
            local ok, reason = pcall(shop.inspect)
            assert(not ok and reason.message == "The arguments fit no overload. Expected (value: unknown) | (value: unknown, depth: number)")
            for _, value in { 1, "a", {}, false } do
                assert(shop.echo(value) == value)
            end
            assert(shop.echo(nil) == nil and not pcall(shop.echo))
            assert(not pcall(shop.add) and not pcall(shop.count, 3) and not pcall(shop.count, "a", 1, 2))
            assert((shop.audit ~= nil) == audited and shop.internal == nil)
            assert(not pcall(function() shop.count = nil end))
            assert(shop.deliver("tea") == 9)
            return shop.count
        }, "shop");
        rt.step(0, 4);
        enforce(desk.waiting.succeed(9));
        rt.step(0, 4);
        enforce(task.status == TaskStatus.completed, task.diagnostic.message);
        count.release();
    }

    auto rt = new Runtime;
    assertThrown!LuauException(rt.registerModule("@native/clash", new Extra, new Clash));
    auto other = new Runtime;
    scope (exit)
        other.close();
    assertThrown!LuauException(other.registerModule("@native/none", cast(Extra) null));
}

// The application chooses what a script reads from its exceptions. Everything else stays generic.
unittest
{
    import std.exception : assertThrown, collectException, enforce;

    string[] reported;
    RuntimeOptions options;
    options.vm.nativeErrorSink = (Exception failure) { reported ~= failure.msg; };
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    auto vm = rt.vm;
    auto kept = vm.newTable();
    int refused;
    // Each library registers the classes that it throws, in any order.
    vm.registerException((StorageError failure) {
        // A conversion cannot reach the VM, through whatever the host holds.
        foreach (attempt; [
            () { vm.execute("return 1", "conversion"); }, () {
                kept.set("key", 1);
            }, () { vm.collect(); }, () {
                rt.context.start("return", "conversion");
            }, () { rt.step(100, 1); }, () { rt.close(); }, () {
                vm.registerException((RefusedError _) => null);
            }
        ])
            refused += collectException!LuauException(attempt()) !is null;
        kept.set("key", failure.msg);
        return new LuauException(Failure.argument, "Unreachable");
    });
    vm.registerException((RefusedError failure) => null);
    vm.registerException((DomainError failure) => new LuauException(Failure.argument,
            failure.msg, "stock"));
    vm.registerException((EmptyError failure) => new LuauException(Failure.limit,
            "Nothing left", "empty"));
    assertThrown!LuauException(vm.registerException((DomainError failure) => null));
    LuauException delegate(Exception) missing;
    assertThrown!LuauException(vm.registerException(missing));
    static assert(!__traits(compiles, vm.registerException((LuauException failure) => failure)));
    Gate gate = new Gate(1);
    rt.registerModule("@native/shop", new Shelf);
    vm.registerFunction("fail", (string kind, string text) {
        switch (kind)
        {
        case "empty":
            throw new EmptyError(text);
        case "special":
            throw new SpecialError(text);
        case "refused":
            throw new RefusedError(text);
        case "storage":
            throw new StorageError(text);
        default:
            throw new Exception(text);
        }
    });
    rt.vm.registerFunction("begin", (Completion!int done) {
        done.start({ throw new DomainError("Out of stock"); }, gate);
    });
    rt.vm.registerFunction("fragile", (Completion!Fragile done, int refusal) {
        done.succeed(Fragile(refusal));
    });
    auto task = rt.context.start(q{
        local shop = require("@native/shop")
        local function refused(code, message, fn, ...)
            local ok, reason = pcall(fn, ...)
            assert(not ok and reason.code == code and reason.message == message, tostring(reason))
        end
        refused("stock", "Out of stock", shop.add, "tea", -1)
        refused("stock", "Out of stock", begin)
        -- The closest class decides, also by keeping the failure private.
        refused("empty", "Nothing left", fail, "empty", "ignored")
        refused("stock", "Special", fail, "special", "Special")
        refused("nativeFailure", "Native callback failed", fail, "refused", "/refused/path")
        refused("nativeFailure", "Native callback failed", fail, "other", "/private/path")
        refused("nativeFailure", "Native callback failed", fail, "storage", "/storage/path")
        -- A result that cannot cross the boundary keeps the code of its error.
        assert(fragile(0) == 7)
        refused("hidden", "Hidden result", fragile, 1)
        refused("stock", "Out of stock", fragile, 2)
        refused("nativeFailure", "Native callback failed", fragile, 3)
    }, "translated");
    foreach (_; 0 .. 12)
        rt.step(0, 8);
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
    enforce(refused == 7 && !kept.contains("key"));
    enforce(reported == [
        "/refused/path", "/private/path", "/storage/path", "/private/path"
    ]);
    assertThrown!LuauException(vm.registerException((Exception failure) => null));
}

// The exports of a module hold every function, so its registration keeps one reference.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    immutable before = rt.vm.referenceCount;
    rt.registerModule("@native/objects", new Desk, new Extra);
    enforce(rt.vm.referenceCount == before + 1);
    ManualBinding one = {
        Declaration.function_("one", apiType!double), (call) => call.append(1)
    };
    rt.registerModule("@native/manual", [one]);
    enforce(rt.vm.referenceCount == before + 2);
}

// Every accepted limit fits the clock, and `Duration.max` is the only one that means none.
unittest
{
    import std.exception : assertThrown, enforce;

    enum longest = int.max.msecs;
    immutable refused = [
        Duration.zero, -1.hnsecs, longest + 1.hnsecs, Duration.max - 1.hnsecs
    ];
    RuntimeOptions options;

    foreach (value; refused)
    {
        options.operationTimeout = value;
        assertThrown!LuauException(new Runtime(options));
    }

    foreach (value; [longest, Duration.max])
    {
        options.operationTimeout = value;
        auto rt = new Runtime(options);
        scope (exit)
            rt.close();
        rt.vm.registerFunction("work", delegate(Completion!int done, bool own) {
            foreach (wrong; refused)
                assertThrown!LuauException(done.timeout = wrong);
            if (own)
                done.timeout = value;
            done.start({});
        });

        foreach (own; ["true", "false"])
            rt.context.start("work(" ~ own ~ ")", "longest");
        rt.step(0, 2);
        enforce((rt.pause(0) == Duration.max) == (value == Duration.max));
        enforce(!rt.hasImmediateWork && rt.stats.pendingOperations == 2);
    }
}

// A step that has no time left starts one operation and leaves the rest to the next steps.
unittest
{
    import std.exception : enforce;

    foreach (broken; [false, true])
    {
        auto rt = new Runtime;
        scope (exit)
            rt.close();
        enum places = 3, total = 3 * places;
        auto gate = new Gate(places, total);
        Completion!int[] running;
        uint started;
        bool failing;
        rt.vm.registerFunction("work", delegate(Completion!int done) {
            done.start({
                ++started;
                if (failing)
                    throw new LuauException(Failure.runtime, "Cannot start", "broken");
                running ~= done;
            }, gate);
        });

        // Every answer arrives and gives its place back, and nothing starts yet.
        void answer()
        {
            foreach (Completion!int done; running)
                enforce(done.succeed(1) && rt.accept());
            running = null;
        }

        Task[] tasks;
        foreach (_; 0 .. total)
            tasks ~= rt.context.start("work()", "late");
        rt.step(0, total);
        enforce(started == places && gate.queued == total - places);
        answer();
        failing = broken;

        // The limit has passed already, whatever the speed of the machine.
        foreach (i; 1 .. places + 1)
        {
            enforce(rt.hasImmediateWork && !rt.receive(MonoTime.zero));
            enforce(started == places + i && gate.queued == total - places - i);
        }

        failing = false;
        if (!broken)
            answer();
        else
            while (rt.accept())
            {
            }

        // With time left, everything that has a place starts at once.
        enforce(rt.receive(MonoTime.max) && started == total && !gate.queued);
        answer();
        rt.step(1, total);
        foreach (i, Task task; tasks)
            enforce(task.status == (broken && i >= places && i < 2 * places
                    ? TaskStatus.failed : TaskStatus.completed), task.diagnostic.message);
        enforce(!gate.running && !rt.stats.pendingOperations && !rt.hasImmediateWork);
    }
}

// An answer can free a gate in the same step that ends a queued wait.
unittest
{
    import core.thread : Thread;
    import core.time : seconds;
    import std.exception : enforce;

    foreach (immediate; [false, true])
    {
        auto rt = new Runtime;
        scope (exit)
            rt.close();
        auto first = new Gate(1, 1);
        auto second = new Gate(1, 2);
        Completion!int held, healthy;
        int launches, notices;
        rt.vm.registerFunction("work", (Completion!int done, int index) {
            if (index == 1)
                done.start({ held = done; }, first);
            else if (index == 2)
            {
                done.timeout = 10.msecs;
                done.onCancel((reason) nothrow{ ++notices; });
                done.start({
                    ++launches;
                    if (immediate)
                        done.succeed(2);
                }, first, second);
            }
            else
                done.start({ healthy = done; }, second);
        });
        Task a = rt.context.start("work(1)", "active");
        Task b = rt.context.start("work(2)", "waiting");
        Task c = rt.context.start("work(3)", "next");
        rt.step(0, 3);
        enforce(first.queued == 1 && second.queued == 2);
        immutable limit = MonoTime.currTime + 2.seconds;
        while (rt.pause(0) > Duration.zero && MonoTime.currTime < limit)
            Thread.sleep(1.msecs);
        enforce(rt.pause(0) == Duration.zero && held.succeed(1));
        rt.step(0, 3);
        enforce(!launches && !notices && b.diagnostic.code == "timeout");
        enforce(!first.running && !first.queued && !second.queued && second.running == 1);
        enforce(healthy.succeed(3));
        rt.step(0, 3);
        enforce(a.status == TaskStatus.completed && c.status == TaskStatus.completed);
        enforce(!rt.stats.pendingOperations && !second.running && rt.pause(0) == Duration.max);
    }
}

// Gates admit in order, all places of an operation together, and refuse beyond a short queue.
unittest
{
    import core.time : seconds;
    import std.exception : assertThrown, enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    auto service = new Gate(2, 3), user = new Gate(1, 2);
    Completion!int[string] running;
    string[] order;
    void delegate() onStart;
    rt.vm.registerFunction("work", delegate(Completion!int done, string name, bool personal) {
        auto begin = () {
            if (name == "broken")
                throw new LuauException(Failure.runtime, "Cannot start", "broken");
            order ~= name;
            running[name] = done;
            if (name == "closer")
                onStart();
        };

        done.timeout = 100.seconds;
        if (personal ? done.start(begin, user, service) : done.start(begin, service))
            return;
        if (name == "polite")
            done.fail("Come back later", "busy");
    });

    double now = 0;
    Task run(string name, bool personal)
    {
        import std.conv : to;

        auto task = rt.context.start("work('" ~ name ~ "', " ~ personal.to!string ~ ")", name);
        rt.step(++now, 1);
        return task;
    }

    void finish(string name)
    {
        enforce(running[name].succeed(1));
        running.remove(name);
        foreach (_; 0 .. 2)
            rt.step(++now, 8);
    }

    auto a = run("a", true), b = run("b", true), c = run("c", false), d = run("d", false);
    // `b` waits for the user and keeps a claim on the service, so neither `c` nor `d` starts.
    enforce(order == ["a"] && service.running == 1 && service.queued == 3 && user.queued == 1);
    enforce(rt.stats.queuedOperations == 3 && rt.stats.pendingOperations == 4);
    enforce(run("refused", false).diagnostic.code == "limit");
    auto polite = run("polite", false);
    rt.step(++now, 1);
    enforce(polite.diagnostic.code == "busy");
    finish("a");
    enforce(a.status == TaskStatus.completed && order == ["a", "b", "c"]);

    // A queued operation that ends never starts, and the next one takes its turn.
    auto e = run("broken", false), f = run("f", false);
    d.cancel();
    enforce(service.queued == 2 && order.length == 3);
    finish("b");
    enforce(e.diagnostic.code == "broken" && order == ["a", "b", "c", "f"]);
    enforce(service.running == 2 && !service.queued && !user.running);

    // An abandoned worker keeps its place, and its answer lets the next one start.
    auto g = run("g", false);
    c.cancel();
    rt.step(++now, 8);
    enforce(service.running == 2 && service.queued == 1);
    enforce(!running["c"].fail("stopped"));
    rt.step(++now, 8);
    enforce(order[$ - 1] == "g" && service.running == 2);

    // The time in the queue counts, and the refused start leaves nothing behind.
    auto h = run("h", false);
    rt.expireOperations(MonoTime.currTime + 200.seconds, MonoTime.max);
    rt.step(++now, 8);
    enforce(h.diagnostic.code == "timeout" && !service.queued && order[$ - 1] == "g");
    foreach (Completion!int sink; running)
        sink.fail("over");
    rt.step(++now, 8);
    enforce(!service.running && !user.running && !rt.stats.abandonedOperations);
    enforce(!rt.stats.pendingOperations && !rt.hasImmediateWork);

    // The claim of an operation that is cancelled in the queue lets others start at once.
    auto i = run("i", true), j = run("j", true), k = run("k", false);
    enforce(order[$ - 1] == "i" && service.queued == 2);
    j.cancel();
    enforce(rt.hasImmediateWork);
    rt.step(++now, 8);
    enforce(order[$ - 1] == "k" && !service.queued && service.running == 2);
    i.cancel();
    k.cancel();

    // The work closes a context whose task is queued already. The task does not get its turn.
    auto doomed = rt.context.child();
    onStart = &doomed.close;
    run("closer", false);
    auto late = doomed.start("work('late', false)", "late");
    enforce(!running["i"].fail("stopped") && order[$ - 1] == "k");
    rt.step(++now, 8);
    enforce(order[$ - 1] == "closer" && late.status == TaskStatus.cancelled);
    enforce(doomed.closed && !doomed.usage.runs);

    // A gate serves one runtime, and appears once in a request.
    auto other = new Runtime;
    scope (exit)
        other.close();
    other.vm.registerFunction("foreign", delegate(Completion!int done) {
        done.start({}, service);
    });
    other.vm.registerFunction("repeated", delegate(Completion!int done) {
        auto gate = new Gate(4);
        done.start({}, gate, gate);
    });
    foreach (name; ["foreign", "repeated"])
    {
        auto task = other.context.start(name ~ "()", name);
        other.step(0, 1);
        enforce(task.diagnostic.code == "argument");
    }
    assertThrown!LuauException(new Gate(0));
}

// Threads answer while tasks are cancelled and time out. No limit is ever exceeded and
// nothing is left over.
unittest
{
    import core.atomic : atomicLoad, atomicOp;
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;
    import std.exception : enforce;
    import std.random : Random, uniform;

    static shared int inside, most;
    __gshared Completion!int[] jobs;
    __gshared bool over;
    auto lock = new Mutex;
    auto filled = new Condition(lock);
    void serve()
    {
        while (true)
        {
            Completion!int job;

            synchronized (lock)
            {
                while (!jobs.length && !over)
                    filled.wait();
                if (!jobs.length)
                    return;
                job = jobs[0];
                jobs = jobs[1 .. $];
            }

            Thread.yield();
            atomicOp!"-="(inside, 1);
            if (job.cancelled)
                job.fail("stopped");
            else
                job.succeed(1);
        }
    }

    Thread[] workers;
    foreach (_; 0 .. 4)
        workers ~= new Thread(&serve).start();
    void stop()
    {
        synchronized (lock)
        {
            over = true;
            filled.notifyAll();
        }
        foreach (Thread worker; workers)
            worker.join();
        jobs = null;
        over = false;
    }

    scope (exit)
        stop();

    RuntimeOptions options;
    options.maxPending = 24;
    auto signal = new WakeSignal;
    options.wake = &signal.notify;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    auto service = new Gate(5, 12);
    Gate[3] users = [new Gate(2, 4), new Gate(2, 4), new Gate(2, 4)];
    rt.vm.registerFunction("work", delegate(Completion!int done, int user) {
        done.timeout = 40.msecs;
        done.start({
            synchronized (lock)
            {
                atomicOp!"+="(inside, 1);
                assert(atomicLoad(inside) <= 5);
                jobs ~= done;
                filled.notify();
            }
        }, users[user], service);
    });

    auto random = Random(11);
    Task[] live;
    double now = 0;
    foreach (round; 0 .. 600)
    {
        import std.conv : to;

        if (rt.canSchedule(1))
            live ~= rt.context.start("for i = 1, 6 do pcall(work, " ~ uniform(0,
                    3, random).to!string ~ ") end", "client");
        if (uniform(0, 4, random) == 0)
            live[uniform(0, $, random)].cancel();
        rt.step(now += 0.01, 64);
        enforce(service.running <= 5
                && rt.stats.pendingOperations + rt.stats.abandonedOperations <= 24);
        foreach (Gate user; users)
            enforce(user.running <= 2 && user.queued <= 4);
    }

    foreach (round; 0 .. 20_000)
    {
        rt.step(now += 0.01, 64);
        if (!rt.stats.tasks && !rt.stats.abandonedOperations)
            break;
        if (!rt.hasImmediateWork)
            signal.wait(5.msecs);
    }

    enforce(!rt.stats.tasks && !rt.stats.abandonedOperations
            && !rt.stats.pendingOperations && !rt.stats.queuedOperations
            && !rt.stats.timers && !rt.stats.queuedBytes);
    enforce(!service.running && !service.queued);
    foreach (Gate user; users)
        enforce(!user.running && !user.queued);
}

// A wait keeps the signal that it waits for, however the script reached the function.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    Signal!int signal = rt.context.newSignal!int();
    signal.closeWhenAbandoned();
    rt.vm.registerFunction("get", delegate() => signal);
    auto task = rt.context.start(q{
        local function find(): any
            return get().wait
        end
        local wait = find()
        -- Overwrite what the calls left on the stack, which the collector still sees.
        assert(select("#", table.unpack(table.create(100, 0))) == 100)
        assert(wait(nil) == 6)
    }, "detached");

    foreach (tick; 0 .. 3)
    {
        rt.step(tick, 4);
        rt.collect();
    }

    signal.emit(6);
    rt.step(3, 4);
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
}

// Signals that refer to each other or live in a module follow the same rule.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.addModule("@project/keep.luau", "return {}");
    int heard;
    rt.vm.registerFunction("heard", delegate() { ++heard; });
    auto task = rt.context.start(q{
        local signal = require("@std/signal")
        local keep = require("@project/keep")
        local a, b = signal.new(), signal.new()
        a.event:connect(function() b:emit() end)
        b.event:connect(function() a:emit() end)
        local c = signal.new()
        keep.connection = c.event:connect(function() c:close() end)
        local kept = signal.new()
        kept.event:connect(heard)
        keep.emit = kept.emit
        -- A delivery that still runs keeps its signal.
        local d = signal.new()
        d.event:connect(function() task.wait(2) heard() end)
        d:emit()
    }, "cycles");
    double now = 0;
    void settle()
    {
        rt.step(++now, 16);
        rt.collect();
    }

    settle();
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
    settle();
    enforce(rt.stats.connections == 2);
    foreach (_; 0 .. 3)
        settle();
    enforce(heard == 1 && rt.stats.connections == 1);
    auto last = rt.context.start(q{
        local keep = require("@project/keep")
        assert(not keep.connection.connected)
        keep.emit(nil)
        keep.emit = nil
    }, "@project/last.luau");
    foreach (_; 0 .. 3)
        settle();
    enforce(last.status == TaskStatus.completed, last.diagnostic.message);
    enforce(heard == 2 && !rt.stats.connections);
}

// Every kind of wait refuses a coroutine of the script, and reports a closed signal alike.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    auto baseline = rt.vm.referenceCount;
    auto task = rt.context.start(q{
        local signal = require("@std/signal")
        local source = signal.new()
        local other = task.delay(3, function() end)
        local function nested(fn, ...): (boolean, any)
            return coroutine.wrap(function(...) return pcall(fn, ...) end)(...)
        end
        for _, wait in { task.wait, task.checkpoint, function() task.join(other) end,
            function() source.event:wait() end } do
            local ok, reason = nested(wait)
            assert(not ok and reason.code == "runtime")
        end
        -- Delivered, timed out, closed meanwhile and closed before.
        task.delay(0, function() source:emit(7) end)
        assert(source.event:wait() == 7)
        local _, late: any = pcall(source.event.wait, source.event, 0)
        assert(late.code == "timeout")
        task.delay(0, function() source:close() end)
        for _ = 1, 2 do
            local ok, reason: any = pcall(source.event.wait, source.event)
            assert(not ok and reason.code == "closed" and reason.message == "Signal closed")
        end
        task.cancel(other)
    }, "waits");
    foreach (tick; 0 .. 8)
        rt.step(tick, 16);
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
    enforce(!rt.stats.tasks && !rt.stats.waiters && !rt.stats.timers);
    enforce(rt.vm.referenceCount == baseline);
}

// A task that is cancelled while it joins is not woken by the end of the other one.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    auto task = rt.context.start(q{
        local target = task.delay(2, function() end)
        local joiner = task.spawn(function()
            task.join(target)
            error("woken")
        end)
        task.wait(1)
        task.cancel(joiner)
        assert(task.join(target) == "completed" and joiner.status == "cancelled")
    }, "join");
    foreach (tick; 0 .. 5)
        rt.step(tick, 8);
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
    enforce(!rt.stats.tasks && !rt.stats.failed && rt.stats.cancelled == 1);
}

// Cancellation of the VM retires every task within the time of each step, and closing the runtime
// closes the VM.
unittest
{
    import core.time : usecs;
    import std.algorithm : all;
    import std.exception : assertThrown, enforce;

    auto rt = new Runtime;
    Completion!string[] sinks;
    int released;
    rt.vm.registerFunction("work", (Completion!string done) {
        done.start({ sinks ~= done; });
    });

    auto owner = rt.context.child();
    owner.own({ ++released; });
    Task[] tasks;
    foreach (i; 0 .. 150)
        tasks ~= owner.start([
        "task.wait(9)", "work()", "require('@std/signal').new().event:wait()"
    ][i % 3], "victim");
    rt.step(0, 200);
    enforce(rt.stats.waitingTasks == 150);
    rt.vm.cancellation.request();
    int steps;

    for (; rt.stats.tasks; ++steps)
    {
        enforce(rt.hasImmediateWork && steps < 10_000);
        rt.step(0, StepBudget(1, 20.usecs));
    }

    enforce(steps > 1 && tasks.all!(task => task.status == TaskStatus.cancelled));
    enforce(rt.stats.abandonedOperations == 50 && !released);
    assertThrown!LuauException(rt.vm.execute("return 1", "later"));
    auto vm = rt.vm;
    rt.close();
    enforce(vm.phase == Phase.closed && released == 1);
    enforce(!sinks[0].succeed("late") && sinks[0].cancelled == CancelReason.cancelled);
}

version (unittest)
{
    @ScriptClass(Ownership.scriptOwned) private final class Part : NominalObject
    {
        VM vm;
        string kind;
        ulong key;
        double size = 1;
        this(VM vm, string kind, ulong key)
        {
            this.vm = vm;
            this.kind = kind;
            this.key = key;
        }

        VM bindingVM()
        {
            return vm;
        }

        ulong bindingKey() const nothrow @nogc
        {
            return key;
        }

        string bindingType()
        {
            return kind;
        }
    }
}

version (unittest)
{
    /// What every part can do.
    private final class PartMembers
    {
        Completion!double pending;

        @Expose @property double size(Part part)
        {
            return part.size;
        }

        @Expose @property void size(Part part, double value)
        {
            if (value < 0)
                throw new LuauException(Failure.argument, "Too small");
            part.size = value;
        }

        @Expose @Query @property @Description("What the part is.") string kind(Part part)
        {
            return part.kind;
        }

        @Expose @Description("Makes the part larger.") double grow(Part part, double by = 1)
        {
            return part.size += by;
        }

        @Expose @ScriptName("scale") double times(Part part, int factor)
        {
            return part.size *= factor;
        }

        @Expose @ScriptName("scale") string times(Part part, string text)
        {
            return part.kind ~ text;
        }

        @Expose @Query bool larger(Part part, Part other)
        {
            return part.size > other.size;
        }

        @Expose void measure(Completion!double done, Part part, double factor)
        {
            done.start({ pending = done; });
            enforceSame(part.size * factor);
        }

        private double last;
        private void enforceSame(double value)
        {
            last = value;
        }

        @Expose @Capability("admin") void reset(Part part)
        {
            part.size = 1;
        }

        @Expose @Capability("admin") @property int secret(Part part)
        {
            return 1;
        }
    }

    private final class WheelMembers
    {
        @Expose double turn(Part wheel, double angle)
        {
            return wheel.size * angle;
        }
    }

    private final class AxleMembers
    {
        @Expose int spokes(Part axle)
        {
            return 6;
        }
    }
}

// The methods of a host object become members of a shape. They mix with members that only exist at
// run time, and a shape has the members of its bases.
unittest
{
    import std.algorithm : canFind;
    import std.exception : enforce;

    foreach (admin; [false, true])
    {
        RuntimeOptions options;
        if (admin)
            options.vm.capabilities = ["admin"];
        auto rt = new Runtime(options);
        scope (exit)
            rt.close();
        auto vm = rt.vm;
        vm.register!Part();
        ManualBinding color = {
            Declaration.property("color", apiType!string), (CallContext call) {
                call.append("red");
            }
        };
        ManualBinding shout = {
            Declaration.function_("shout", apiType!string, Parameter("text", apiType!string))
        };
        shout.invoke = (CallContext call) {
            call.append(call.argument(0).read!Part.kind ~ call.argument(1).read!string);
        };
        // The host picks a script function, and the script calls it as the method.
        Function chosen;
        ManualBinding scripted = {
            Declaration.function_("scripted", apiType!double)
        };
        scripted.invoke = (CallContext call) { call.append(chosen); };
        scripted.finish = (CallContext call) {
            call.append(call.argument(1).read!double);
        };

        auto members = new PartMembers;
        vm.registerShape!Part("Part", "", [color], members);
        vm.registerShape!Part("Wheel", "Part", [scripted, shout], new WheelMembers);
        vm.registerShape!Part("Axle", "Wheel", null, new AxleMembers);
        vm.registerShape!Part("Door", "Part", null);
        vm.registerFunction("make", (string kind, double key) => new Part(vm, kind, cast(ulong) key));
        vm.setGlobal("admin", admin);

        auto task = rt.context.start(q{
            local part, wheel, axle, door = make("Part", 1), make("Wheel", 2), make("Axle", 3), make("Door", 4)
            local function refused(expected, fn, ...)
                local ok, reason = pcall(fn, ...)
                assert(not ok and reason.code == "argument" and reason.message == expected, tostring(reason))
            end
            assert(rawequal(part, make("Part", 1)) and part.kind == "Part" and axle.kind == "Axle")
            wheel.size = 4
            assert(wheel:grow(2) == 6 and wheel:grow() == 7 and wheel.size == 7 and part.size == 1)
            assert(part:scale(3) == 3 and part:scale("!") == "Part!" and axle:scale("!") == "Axle!")
            assert(wheel:larger(part) and not part:larger(wheel) and part.color == "red" and axle.color == "red")
            assert(wheel:turn(2) == 14 and axle:turn(3) == 3 and axle:spokes() == 6 and axle:shout("x") == "Axlex")
            assert(wheel:scripted() == 14 and axle:scripted() == 2)

            -- A method belongs to its shape and to the ones that extend it.
            local turn, grow, spokes, run = (wheel :: any).turn, part.grow, axle.spokes, (wheel :: any).scripted
            assert(turn(axle, 1) == 1 and grow(axle, 1) == 2)
            for _, other in { part, door } do
                refused("Wheel.turn needs a Wheel before the arguments. Call it with a colon", turn, other, 1)
                refused("Wheel.scripted needs a Wheel before the arguments. Call it with a colon", run, other)
                refused("Wheel.shout needs a Wheel before the arguments. Call it with a colon", axle.shout, other, "x")
            end
            refused("Axle.spokes needs an Axle before the arguments. Call it with a colon", spokes, wheel)
            refused("Part.grow needs a Part before the arguments. Call it with a colon", grow, 2)
            refused("Part.scale needs a Part before the arguments. Call it with a colon", part.scale, 2)
            refused("Door has no member turn", function() door:turn(1) end)
            refused("Part.kind is read-only", function() part.kind = "x" end)
            refused("Wheel.color is read-only", function() wheel.color = "x" end)
            refused("Axle.turn is read-only", function() axle.turn = 1 end)
            refused("Property size: expected number", function() part.size = "x" end)
            refused("Too small", function() part.size = -1 end)
            refused("Argument by: expected number", part.grow, part, "x")
            refused("Argument other: expected Part", part.larger, part, 1)
            refused("Expected at most 1 argument, got 2", part.grow, part, 1, 2)
            refused("The arguments fit no overload. Expected (factor: number) | (text: string)", part.scale, part, true)
            refused("Argument text: expected string", wheel.shout, wheel, 1)

            assert(pcall(function() part:reset() return part.secret end) == admin)
            if not admin then
                refused("Part has no member reset", function() part:reset() end)
                refused("Part has no member secret", function() return part.secret end)
            end
            -- A suggestion does not give away what the VM lacks.
            local _, reason = pcall(function() return part.secre end)
            assert((string.find(tostring(reason), "Did you mean secret?", 1, true) ~= nil) == admin, tostring(reason))
            assert(wheel:measure(2) == 9)
        }, "members");
        chosen = vm.execute!Function(
                "return function(self) task.wait(0) return self.size * 2 end", "chosen");
        scope (exit)
            chosen.release();
        double now = 0;
        while (task.status != TaskStatus.failed && !members.pending)
            rt.step(++now, 8);
        enforce(task.status == TaskStatus.waiting, task.diagnostic.message ~ task.diagnostic.trace);
        enforce(members.last == 14 && members.pending.succeed(9));
        rt.step(++now, 8);
        enforce(task.status == TaskStatus.completed, task.diagnostic.message ~ task
                .diagnostic.trace);

        immutable text = vm.api.definitions;
        foreach (expected; [
            "    size: number\n",
            "    --- What the part is.\n    read kind: string\n",
            "    --- Makes the part larger.\n    read grow: (self: Part, by: number?) -> number\n",
            "    read scale: ((self: Part, factor: number) -> number) & ((self: Part, text: string) -> string)\n",
            "    read measure: (self: Part, factor: number) -> number\n",
            "declare extern type Wheel extends Part with",
            "    read turn: (self: Wheel, angle: number) -> number\n",
            "declare extern type Axle extends Wheel with",
            "    read scripted: (self: Wheel) -> number\n"
        ])
            enforce(text.canFind(expected), expected ~ "\n" ~ text);
        enforce(text.canFind("secret") == admin && text.canFind("reset") == admin);
        Function grow = vm.execute!Function(
                "return function(part) part:grow() return true end", "effect");
        Function look = vm.execute!Function(
                "return function(part) return part.kind == 'Part' and part:larger(part) == false end",
                "query");
        scope (exit)
        {
            grow.release();
            look.release();
        }
        auto part = new Part(vm, "Part", 1);
        enforce(rt.decide(look, part));
        try
        {
            rt.decide(grow, part);
            enforce(false);
        }
        catch (LuauException refused)
            enforce(refused.diagnostic.kind == Failure.permission);
    }
}

// The metatable of a type also serves a function that a property holds.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.vm.register!Carrier();
    auto carrier = new Carrier;
    rt.vm.setGlobal("carrier", carrier);
    auto task = rt.context.start(q{
        carrier.action = function(self, first, second)
            assert(self == carrier)
            local slept = task.wait(2)
            return first + second, slept
        end
        local sum, slept = carrier:action(3, 4)
        assert(sum == 7 and slept == 2)
        carrier.action = function() task.wait(1) error("inside", 0) end
        local ok, reason = pcall(function() carrier:action() end)
        assert(not ok and reason == "inside")
        -- The result of a call that waits is told apart from the outcome of a host function.
        assert(carrier:echo(5) == 5 and select("#", carrier:nothing()) == 0)
        -- Every such call takes a level of the native stack, and the end of it is an ordinary error.
        local depth = 0
        carrier.action = function(self) depth += 1 self:action() end
        ok, reason = pcall(function() carrier:action() end)
        assert(not ok and string.find(reason, "stack overflow", 1, true) and depth > 100)
        carrier.action = 3
        ok, reason = pcall(function() carrier:action() end)
        assert(not ok and string.find(reason, "attempt to call a number value", 1, true))
        carrier.action = nil
    }, "carrier");
    foreach (time; 0 .. 8)
        rt.step(time, 8);
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
}

version (unittest)
{
    @ScriptClass(Ownership.hostOwned) private final class Carrier
    {
        @Expose Value action;
        @Expose void echo(Completion!int done, int value)
        {
            done.succeed(value);
        }

        @Expose void nothing(Completion!void done)
        {
            done.succeed();
        }
    }
}

// Logical subtypes share one D class. Members come from their shapes and are inherited.
unittest
{
    import std.algorithm : canFind;
    import std.exception : assertThrown, enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    auto vm = rt.vm;
    vm.register!Part();
    ManualBinding size = {
        Declaration.property("size", apiType!double, true), (CallContext call) {
            call.append(call.argument(0).read!Part.size);
        }, (CallContext call) {
            call.argument(0).read!Part.size = call.argument(2).read!double;
        }
    };

    ManualBinding grow = {
        Declaration.function_("grow", apiType!double, Parameter("by",
                apiType!double)), (CallContext call) {
            Part part = call.argument(0).read!Part;
            call.append(part.size += call.argument(1).read!double);
        }
    };

    // The host resolves the function, the script calls it and the host checks its result.
    Function twice;
    ManualBinding scripted = {Declaration.function_("scripted", apiType!double)};

    scripted.invoke = (CallContext call) { call.append(twice); };
    scripted.finish = (CallContext call) {
        call.append(call.argument(1).read!double);
    };

    vm.registerShape!Part("Part", "", [size, grow]);
    vm.registerShape!Part("Wheel", "Part", [scripted]);
    assertThrown!LuauException({
        auto other = new VM;
        scope (exit)
            other.close();
        other.register!Part();
        other.registerShape!Part("Orphan", "Missing", null);
    }());
    vm.registerFunction("make", (string kind, double key) => new Part(vm, kind, cast(ulong) key));
    auto task = rt.context.start(q{
        local part, wheel = make("Part", 1), make("Wheel", 2)
        assert(rawequal(part, make("Part", 1)) and part.size == 1)
        wheel.size = 4
        assert(wheel:grow(2) == 6 and part:grow(1) == 2)
        assert(wheel:scripted() == 12)
        assert(not pcall(function() return (part :: any).scripted end))
        assert(not pcall(function() (wheel :: any).scripted = 1 end))
        -- A method of the subtype refuses an object of the base.
        local method = (wheel :: any).scripted
        assert(not pcall(method, part) and not pcall(method, 1))
        assert(not pcall(make, "Unknown", 3) and not pcall(make, "Wheel", 1))
    }, "shapes");
    twice = vm.execute!Function(
            "return function(self) task.wait(0) return self.size * 2 end", "twice");
    foreach (tick; 0 .. 4)
        rt.step(tick, 8);
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
    enforce(vm.registered!Part(2).size == 6 && vm.registeredCount!Part <= 2);

    foreach (text; [
        "declare extern type Wheel extends Part with", "    size: number\n",
        "read grow: (self: Part, by: number) -> number",
        "read scripted: (self: Wheel) -> number"
    ])
        enforce(vm.api.definitions.canFind(text), text);
    foreach (Part part; vm.registeredValues!Part)
        vm.invalidate(part);
    enforce(!vm.registeredCount!Part);
    twice.release();
}

version (unittest)
{
    private size_t idleExecutors(Runtime rt)
    {
        Table idle = rt.executors.get!Table("idle");
        scope (exit)
            idle.release();
        for (size_t count;; ++count)
        {
            Nullable!Coroutine executor = idle.get!(Nullable!Coroutine)(count + 1);
            if (executor.isNull)
                return count;
            executor.get.release();
        }
    }

    /// A table that every script of the runtime can change, as `shared.box`. Globals are frozen.
    private void shareBox(Runtime rt)
    {
        auto box = rt.vm.newTable(), shared_ = rt.vm.newTable();
        shared_.set("box", box);
        rt.vm.install("shared", shared_);
        box.release();
        shared_.release();
    }
}

// An admission keeps a job and no coroutine. The next task runs in the executor of the last one.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.shareBox();
    rt.context.start(q{
        local source = require("@std/signal").new()
        shared.box.source, shared.box.seen, shared.box.count = source, {}, 0
        for _ = 1, 3 do
            source.event:connect(function(value)
                shared.box.seen[coroutine.running()] = true
                shared.box.count += value
            end)
        end
    }, "setup");
    rt.step(0, 1);
    enforce(rt.idleExecutors == 1);

    immutable before = rt.vm.referenceCount;
    auto emitter = rt.context.start(
            "shared.box.source:emit(2) shared.box.source:emit(3)", "emitter");
    rt.step(0, 1);
    // The three listeners of one event share the only handle.
    enforce(rt.stats.queuedEvents == 6 && rt.vm.referenceCount == before + 2);
    enforce(rt.idleExecutors == 1);
    rt.step(0, 6);
    enforce(emitter.status == TaskStatus.completed && rt.vm.referenceCount == before);
    rt.vm.execute(q{
        assert(shared.box.count == 15)
        local executor = next(shared.box.seen)
        assert(next(shared.box.seen, executor) == nil)
        -- It stays out of reach between two tasks.
        assert(coroutine.status(executor) == "suspended")
        assert(not pcall(coroutine.resume, executor) and not pcall(coroutine.close, executor))
    }, "check");

    // A handle exists only while a task waits. The reserve is bounded.
    auto waiting = rt.context.start(q{
        for _ = 1, 100 do
            task.spawn(task.wait, 1)
        end
    }, "waiting");
    rt.step(0, 1);
    enforce(waiting.executor == Coroutine.init && rt.vm.referenceCount == before + 100);
    rt.step(0, 100);
    enforce(rt.stats.waitingTasks == 100 && rt.vm.referenceCount == before + 200);
    enforce(rt.idleExecutors == 0);
    rt.step(2, 100);
    enforce(!rt.stats.tasks && rt.idleExecutors == 64 && rt.vm.referenceCount == before);
    enforce(!rt.executors.get!bool("running"));

    // The job of a listener is gone once the listener runs, even if it waits.
    rt.context.start("shared.box.source.event:once(function() task.wait(1) end) shared.box.source:emit(1)",
            "wait");
    rt.step(3, 8);
    enforce(rt.stats.waitingTasks == 1 && rt.vm.referenceCount == before + 1);
}

// An error, a cancellation and a deadline end the executor. It never comes back.
unittest
{
    import std.exception : enforce;

    RuntimeOptions options;
    options.vm.limits.deadline = 20.msecs;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    rt.shareBox();
    foreach (source; [
        "error('broken')", "task.wait(1) error('broken')", "while true do end",
        "task.wait(1) while true do end", "coroutine.yield(1)",
        "task.wait(1) coroutine.yield()"
    ])
    {
        auto task = rt.context.start("shared.box.used = coroutine.running() " ~ source, "failing");
        foreach (_; 0 .. 2)
            rt.step(rt.now + 2, 1);
        enforce(task.status == TaskStatus.failed && rt.idleExecutors == 0, source);
        enforce(rt.vm.execute!string("return coroutine.status(shared.box.used)",
                "status") == "dead", source);
    }

    // Before the start there is nothing to end, and during a wait the executor goes with the task.
    auto queued = rt.context.start("error('never')", "queued");
    queued.cancel();
    auto waiting = rt.context.start(
            "shared.box.used = coroutine.running() task.wait(9)", "waiting");
    rt.step(rt.now, 4);
    enforce(waiting.executor != Coroutine.init);
    waiting.cancel();
    enforce(queued.status == TaskStatus.cancelled && waiting.status == TaskStatus.cancelled);
    enforce(!rt.stats.tasks && !rt.stats.timers && rt.idleExecutors == 0);
    enforce(rt.vm.execute!string("return coroutine.status(shared.box.used)", "status") == "dead");

    // A task that ends another one still waits as itself.
    auto killer = rt.context.start(q{
        local victim = task.spawn(task.wait, 9)
        task.wait()
        task.spawn(function()
            task.cancel(victim)
            assert(victim.status == "cancelled")
            task.wait()
            victim = nil
        end)
        task.wait(2)
        assert(victim == nil)
    }, "killer");
    foreach (_; 0 .. 6)
        rt.step(rt.now + 1, 4);
    enforce(killer.status == TaskStatus.completed, killer.diagnostic.message);
}

// A request can arrive when the task has already ended. Its executor then belongs to the reserve.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.shareBox();
    auto first = rt.context.start("shared.box.used = coroutine.running() task.wait()", "first");
    rt.step(0, 1);
    Coroutine executor = first.executor.retain();
    scope (exit)
        executor.release();
    rt.step(1, 1);
    enforce(first.status == TaskStatus.completed && rt.idleExecutors == 1);
    rt.machine.retire(rt.executors, executor, false, Table.init, null);
    enforce(rt.idleExecutors == 1);
    auto second = rt.context.start(
            "assert(coroutine.running() == shared.box.used) task.wait()", "second");
    rt.step(2, 1);
    rt.step(3, 1);
    enforce(second.status == TaskStatus.completed, second.diagnostic.message);
}

// A script that uses up the heap fails alone. The others go on, and the garbage does not stay.
unittest
{
    import std.exception : enforce;

    foreach (held; [false, true])
    {
        auto rt = new Runtime;
        scope (exit)
            rt.close();
        auto owner = rt.context.child(), neighbor = rt.context.child();
        auto greedy = owner.start(`
            local function deep(level, finish)
                if level == 0 then
                    finish()
                    return 0
                end
                return 1 + deep(level - 1, finish)
            end
            local function rest()
                task.wait(100)
            end
            for _ = 1, 900 do
                task.spawn(deep, 150, rest)
            end
            task.wait(1)
            -- Its own stack is deep too, so its end shrinks one while nothing is free.
            deep(150, function()
                local chain
                local function keep(size)
                    chain = { chain, buffer.create(size) }
                end
                local size = 65536
                while size > 1 do
                    while pcall(keep, size) do end
                    size = if size > 2048 then size // 2 else size - 8
                end
                ` ~ (held ? "task.wait(9)" : "while true do keep(8) end") ~ `
            end)`, "greedy");
        // It runs right after the greedy one, in the same step.
        auto next = neighbor.start("task.wait(1) assert(#table.create(50000, 1) == 50000)", "next");
        auto modest = neighbor.start(
                "task.wait(2) assert(#table.create(500, 1) == 500) task.wait(1)", "modest");
        foreach (time; 0 .. 5)
            rt.step(time, 2000);
        // A script that catches the refusal keeps the memory, and only its end gives it back.
        Task refused = held ? modest : greedy, other = held ? greedy : modest;
        enforce(rt.stats.waitingTasks == 900 + held && rt.stats.failed == 1 + held);
        enforce(next.status == (held ? TaskStatus.failed : TaskStatus.completed));
        enforce(refused.status == TaskStatus.failed && refused.diagnostic.kind == Failure.limit
                && refused.diagnostic.line > 0, refused.diagnostic.message);
        enforce(other.status == (held ? TaskStatus.waiting
                : TaskStatus.completed), other.diagnostic.message);
        owner.close();
        enforce(!rt.stats.tasks);
        auto later = rt.context.start("assert(#table.create(1000, 1) == 1000)", "later");
        rt.step(9, 8);
        enforce(later.status == TaskStatus.completed, later.diagnostic.message);
    }
}

version (unittest)
{
    /// A function that uses up the heap, whatever the kind and the size of the next request. What it
    /// takes stays in `shared.box.ballast`.
    private Function heapFiller(Runtime rt)
    {
        return rt.vm.execute!Function(q{
            local function keep(make, size)
                shared.box.ballast = { shared.box.ballast, make(size) }
            end
            -- Luau serves objects, and the arrays of tables and stacks, from pages of their own.
            local kinds = { table.create, buffer.create }
            return function()
                for _, make in kinds do
                    local size = 65536
                    while size > 1 do
                        while pcall(keep, make, size) do end
                        size = if size > 1024 then size // 2 else size - 1
                    end
                end
            end
        }, "filler");
    }

    private Table[] fillReferences(Runtime rt, Table value)
    {
        Table[] ballast;
        try
            while (true)
                ballast ~= value.retain();
                catch (LuauException refused)
                    return ballast;
    }
}

// Nothing that ends needs free memory or a free reference. The Luau side sees the end as usual.
unittest
{
    import std.conv : to;
    import std.exception : assertThrown, enforce;

    foreach (starved; ["memory", "references"])
    {
        immutable full = starved == "memory";
        RuntimeOptions options;
        options.vm.limits.vmBytes = 2 << 20;
        options.vm.limits.references = full ? 100_000 : 400;
        auto rt = new Runtime(options);
        scope (exit)
            rt.close();
        rt.shareBox();
        auto owner = rt.context.child();
        Signal!int signal = owner.newSignal!int(), other = rt.context.newSignal!int();
        rt.vm.setGlobal("signal", signal);
        rt.vm.setGlobal("other", other);
        Task[] victims;
        int broken;
        rt.vm.registerFunction("drop", (int at) {
            try
                victims[at - 1].cancel();
            catch (LuauException refused)
                ++broken;
        });
        auto setup = owner.start(q{
            local own = require("@std/signal").new()
            local function deep(level)
                if level == 0 then
                    task.wait(90)
                    return 0
                end
                return 1 + deep(level - 1)
            end
            shared.box.log = table.create(40)
            shared.box.handles = { task.delay(90, print), task.spawn(function() own.event:wait() end) }
            for level = 20, 100, 20 do
                table.insert(shared.box.handles, task.spawn(deep, level))
            end
            for _ = 1, 3 do
                signal:connect(function() end)
                own.event:connect(function() end)
            end
            task.wait(90)
        }, "setup");
        // Every second wait is on the other signal, so the table of the first has no natural order.
        Task[] waiters;
        string expected;
        foreach (int number; 1 .. 21)
        {
            waiters ~= rt.context.start("local ok, reason = pcall(signal.wait, signal) table.insert(shared.box.log, "
                    ~ number.to!string ~ ") assert(reason.code == 'closed')", "waiter");
            rt.context.start("other:wait()", "other");
            expected ~= number.to!string ~ " ";
        }
        foreach (_; 0 .. 60)
            victims ~= rt.context.start("other:wait()", "victim");
        Task[] brief;
        foreach (_; 0 .. 60)
            brief ~= rt.context.start("task.wait(1)", "brief");
        // The stack of each caller ends at a different distance from the call.
        foreach (int at; 1 .. 61)
            rt.context.start("local at = " ~ at.to!string ~ q{
                local function descend(level)
                    if level > 0 then
                        return 1 + descend(level - 1)
                    end
                    task.wait(1)
                    drop(at)
                    return 0
                end
                descend(at)
            }, "caller");
        rt.step(0, 400);
        enforce(rt.stats.connections == 6 && !rt.stats.failed);

        auto fill = rt.heapFiller;
        Function drain = rt.vm.execute!Function(
                "return function() shared.box.ballast = nil end", "drain");
        auto value = rt.vm.newTable();
        Table[] handles;
        void exhaust()
        {
            if (full)
                fill.call();
            else
                handles ~= rt.fillReferences(value);
        }

        exhaust();
        rt.step(1, 60);
        foreach (Task task; brief)
            enforce(task.status == TaskStatus.completed, task.diagnostic.message);
        foreach (_; 0 .. 60)
        {
            exhaust();
            rt.step(1, 1);
        }
        // Luau can refuse the frame of the call, and then nothing has started.
        enforce(!broken && rt.stats.cancelled > 20);
        exhaust();
        signal.close();
        exhaust();
        victims[$ - 1].cancel();
        owner.close();
        enforce(owner.closed && setup.status == TaskStatus.cancelled && !rt.stats.connections);

        // The limit holds again.
        if (full)
            assertThrown!LuauException(rt.vm.newBuffer(options.vm.limits.vmBytes));
        foreach (Table handle; handles)
            handle.release();
        drain.call();
        other.close();
        rt.machine.nextRelief = MonoTime.zero;
        rt.step(2, 200);
        enforce(rt.vm.execute!string("return table.concat(shared.box.log, ' ') .. ' '",
                "order") == expected);
        rt.vm.execute(q{
            for _, handle in shared.box.handles do
                assert(handle.status == "cancelled")
            end
        }, "check");
        foreach (Task task; waiters)
            enforce(task.status == TaskStatus.completed, task.diagnostic.message);

        // What the host refused leaves no garbage behind either.
        foreach (_; 0 .. 2)
        {
            fill.call();
            drain.call();
            rt.step(3, 1);
        }
        auto later = rt.context.start("assert(#table.create(1000, 1) == 1000)", "later");
        rt.step(3, 1);
        enforce(later.status == TaskStatus.completed, later.diagnostic.message);
    }
}

// The collector knows how much room the limit leaves, so garbage never fills the heap by itself.
unittest
{
    import core.time : hours;
    import std.array : replicate;
    import std.exception : assertThrown, enforce;

    RuntimeOptions options;
    options.vm.limits.deadline = 1.hours;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    rt.shareBox();
    auto task = rt.context.start(q{
        local kept = {}
        for index = 1, 28 * 16 do
            kept[index] = buffer.create(65400)
        end
        for index = 1, 200000 do
            local garbage = { index, { tostring(index) } }
        end
        assert(kept[28 * 16])
    }, "tight");
    rt.step(0, StepBudget(1, 1.hours));
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);

    // A refusal is answered at once, and the next ones wait in proportion to what that cost.
    rt.context.start(q{
        while true do
            shared.box.seen = setmetatable({ {} }, { __mode = "v" })
            pcall(table.create, 2 ^ 24)
            task.wait()
        end
    }, "insistent");
    bool collected()
    {
        return rt.vm.execute!bool("return shared.box.seen[1] == nil", "seen");
    }

    rt.machine.nextRelief = MonoTime.zero;
    rt.step(1, 1);
    enforce(collected && rt.machine.nextRelief > MonoTime.zero);
    rt.machine.nextRelief = MonoTime.max;
    foreach (time; 2 .. 9)
    {
        rt.step(time, 1);
        enforce(!collected);
    }
    rt.machine.nextRelief = MonoTime.zero;
    rt.step(9, 0);
    enforce(collected);
    rt.machine.nextRelief = MonoTime.max;

    // The host gets a second chance if garbage was in the way, and an error if it was not.
    auto fill = rt.heapFiller;
    Function drain = rt.vm.execute!Function(
            "return function() shared.box.ballast = nil end", "drain");
    foreach (_; 0 .. 4)
    {
        // The last thing that did not fit leaves garbage.
        rt.collect();
        fill.call();
    }
    immutable large = "print('" ~ "x".replicate(200_000) ~ "')";
    assertThrown!LuauException(rt.context.start(large, "full"));
    enforce(rt.stats.tasks == 1);
    drain.call();
    auto last = rt.context.start(large, "last");
    rt.step(10, 2);
    enforce(last.status == TaskStatus.completed, last.diagnostic.message);
}

// Closing obeys neither the cancellation of the VM nor a deadline.
unittest
{
    import std.exception : enforce;

    foreach (cancelled; [true, false])
    {
        auto rt = new Runtime;
        auto owner = rt.context.child();
        Signal!int signal = owner.newSignal!int();
        auto listener = signal.connect((int value) {});
        auto disconnected = signal.connect((int value) {});
        bool closed;
        owner.onClose(() nothrow{ closed = true; });
        if (cancelled)
            rt.vm.cancellation.request();
        else
            rt.machine.restrictExecution(1.hnsecs);
        disconnected.disconnect();
        owner.close();
        enforce(closed && !listener.connected && !rt.stats.connections);
        rt.step(0, 1);
        rt.close();
    }
}

// The scheduler keeps the executor of a task that starts to wait without a free reference. Other
// handles stay under the limit.
unittest
{
    import std.exception : assertThrown, enforce;

    RuntimeOptions options;
    options.vm.limits.references = 60;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    Task[] tasks;
    foreach (_; 0 .. 8)
        tasks ~= rt.context.start(q{
            local other = task.spawn(task.wait, 9)
            task.wait(1)
            task.cancel(other)
            assert(other.status == "cancelled")
        }, "waiting");
    foreach (time; 0 .. 3)
    {
        auto value = rt.vm.newTable();
        auto handles = rt.fillReferences(value);
        // Each script admits one task, which takes a reference like any other value of a script.
        // The nine leave none for the executors of the last tasks.
        if (!time)
            foreach (ref Table handle; handles[$ - 9 .. $])
                handle.release();
        rt.step(time, 32);
        if (!time)
        {
            enforce(rt.stats.waitingTasks == 16);
            assertThrown!LuauException(value.retain());
        }
        foreach (Table handle; handles)
            handle.release();
        value.release();
    }
    foreach (Task task; tasks)
        enforce(task.status == TaskStatus.completed, task.diagnostic.message);
    enforce(!rt.stats.tasks && rt.stats.cancelled == 8);
}

// An idle executor retains nothing of what it ran.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.shareBox();
    rt.context.start("shared.box.weak = setmetatable({}, { __mode = 'v' })", "setup");
    rt.step(0, 1);
    foreach (wait; ["", "task.wait()"])
    {
        auto task = rt.context.start("local wait = function() " ~ wait ~ " end " ~ q{
            local source = require("@std/signal").new()
            local argument, payload = {}, {}
            local function work(value)
                assert(value == argument)
                wait()
            end
            local function listener(value)
                assert(value == payload)
                wait()
            end
            source.event:connect(listener)
            task.spawn(work, argument)
            source:emit(payload)
            for _, value in { source, argument, payload, work, listener } do
                table.insert(shared.box.weak, value)
            end
            assert(shared.box.weak[5])
        }, "retention");
        foreach (i; 0 .. 4)
            rt.step(rt.now + 1, 8);
        enforce(task.status == TaskStatus.completed && !rt.stats.tasks
                && !rt.stats.failed, task.diagnostic.message);
        enforce(rt.idleExecutors > 0);
        rt.collect();
        rt.collect();
        rt.vm.execute("assert(next(shared.box.weak) == nil)", "collected");
        enforce(!rt.stats.connections);
    }
}

// Listeners can emit to the signal that called them. Each one occupies its own executor.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    auto task = rt.context.start(q{
        local source = require("@std/signal").new()
        local log, once = {}, 0
        source.event:once(function()
            once += 1
            source:emit(2)
        end)
        source.event:connect(function(depth)
            table.insert(log, "a" .. depth)
            if depth < 3 then
                source:emit(depth + 1)
            end
            task.wait()
            table.insert(log, "z" .. depth)
        end)
        source:emit(1)
        task.wait(5)
        assert(once == 1)
        assert(table.concat(log, " ") == "a1 a2 a2 a3 a3 z1 z2 z2 z3 z3", table.concat(log, " "))
    }, "recursive");
    foreach (time; 0 .. 8)
        rt.step(time, 32);
    enforce(task.status == TaskStatus.completed && !rt.stats.failed, task.diagnostic.message);
}

// The host starts and reads modules under the rules of `require`.
unittest
{
    import std.algorithm : canFind;
    import std.exception : collectException, enforce;

    @ScriptRecord static struct Settings
    {
        string name;
        int level;
    }

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    int loads;
    rt.vm.registerFunction("loaded", () { ++loads; }, true);
    rt.vm.registerFunction("effect", () {});
    rt.vm.registerFunction("again", () {
        rt.importModule!Value("@project/cycle");
    }, true);
    rt.addModule("@project/main.luau", q{
        loaded()
        local helper = require("./helper")
        return function(first, second)
            task.wait()
            helper(first + second)
        end
    });
    rt.addModule("@project/helper.luau", "return function(sum) assert(sum == 5) end");
    rt.addModule("@project/settings.luau", "loaded() return { name = 'dark', level = 3 }");
    rt.addModule("@project/broken.luau", "local a = 1\nerror('no config')");
    rt.addModule("@project/syntax.luau", "return\nlocal = 1");
    rt.addModule("@project/number.luau", "return 7");
    rt.addModule("@project/waits.luau", "task.wait() return 1");
    rt.addModule("@project/cycle.luau", "again() return 1");
    rt.addModule("@project/active.luau", "pcall(effect) return 1");
    rt.addModule("@project/nothing.luau", "return nil");
    rt.addModule("@project/silent.luau", "");
    rt.addModule("@project/pair.luau", "return 1, 2");
    rt.addAlias("app", "@project");

    auto context = rt.context.child();
    auto tasks = [
        context.startModule("@project/main", 2, 3),
        context.startModule("@app/main", 4, 1)
    ];
    // The import belongs to the task.
    enforce(!loads && tasks[0].diagnostic == Diagnostic.init);
    foreach (time; 0 .. 2)
        rt.step(time, 8);
    foreach (Task task; tasks)
        enforce(task.status == TaskStatus.completed, task.diagnostic.message);
    enforce(loads == 1);

    Diagnostic failure(string id)
    {
        auto task = context.startModule(id);
        rt.step(rt.now + 1, 8);
        enforce(task.status == TaskStatus.failed, id);
        return task.diagnostic;
    }

    foreach (_; 0 .. 2)
    {
        auto broken = failure("@project/broken");
        enforce(broken.kind == Failure.moduleLoad
                && broken.source == "@project/broken.luau" && broken.line == 2, broken.trace);
        auto syntax = failure("@project/syntax");
        enforce(syntax.source == "@project/syntax.luau" && syntax.line == 2, syntax.message);
    }

    auto number = failure("@project/number");
    enforce(number.message == "Module @project/number does not return a function");
    enforce(number.source == "@project/number" && number.code == "moduleLoad"
            && !number.trace.length);
    enforce(failure("@project/none").message.canFind("Module not found"));
    enforce(failure("./main").kind == Failure.moduleLoad);
    enforce(failure("@self/main").kind == Failure.moduleLoad);
    enforce(failure("@project/waits").message.canFind("A module cannot wait while it loads"));

    // Reading works where effects do not, also the first time.
    rt.readOnly({
        enforce(rt.importModule!Settings("@project/settings") == Settings("dark", 3));
        enforce(rt.importModule!int("@project/number") == 7);
    });
    enforce(loads == 2);
    Table shared_ = rt.importModule!Table("@app/settings");
    enforce(shared_.get!int("level") == 3 && loads == 2);
    shared_.release();
    LuauException cycle = collectException!LuauException(rt.importModule!int("@project/cycle"));
    enforce(cycle && cycle.msg.canFind("Module cycle"));
    foreach (name; ["nothing", "silent", "pair"])
    {
        immutable id = "@project/" ~ name;
        LuauException uneven = collectException!LuauException(rt.importModule!Value(id));
        enforce(uneven && uneven.msg == id ~ " must return exactly one value", id);
        enforce(uneven.diagnostic.kind == Failure.moduleLoad);
    }
    LuauException mistyped = collectException!LuauException(
            rt.importModule!string("@project/number"));
    enforce(mistyped && mistyped.msg == "@project/number: expected string");
    enforce(mistyped.diagnostic.kind == Failure.argument);
    enforce(collectException!LuauException(rt.readOnly({
                rt.importModule!int("@project/active");
            })));
}

// A deadline ends the import of a module and not the module.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    bool slow = true;
    rt.vm.registerFunction("pause", () { return slow; }, true);
    rt.addModule("@project/slow.luau", "while pause() do end return function() end");
    auto task = rt.context.startModule("@project/slow");
    rt.step(0, StepBudget(1, 1000.msecs, 2.msecs));
    enforce(task.diagnostic.kind == Failure.timeout && task.diagnostic.line == 1);
    enforce(task.diagnostic.source == "@project/slow.luau" && !rt.stats.failedModules);
    slow = false;
    auto again = rt.context.startModule("@project/slow");
    rt.step(1, 1);
    enforce(again.status == TaskStatus.completed, again.diagnostic.message);
}

// A failure points at the script, however the task started, and never at the Luau libraries.
unittest
{
    import std.algorithm : canFind;
    import std.exception : enforce;
    import std.string : lineSplitter;

    RuntimeOptions options;
    options.vm.limits.deadline = 20.msecs;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    rt.vm.registerFunction("refuse", delegate() {
        throw new LuauException(Failure.permission, "Refused", "refused");
    });
    rt.vm.registerFunction("foreign", delegate() {
        throw new LuauException(Failure.runtime, "Foreign", null, null, "elsewhere");
    });
    rt.addModule("@project/library.luau", q{return {
        fail = function() error("library") end,
        call = function(fn) fn() end,
    }});
    rt.addModule("@project/entry.luau", "return function()\n\ntask.spawn(3)\nend");
    rt.addModule("@project/caller.luau",
            "local library = require('./library')\nreturn function()\nlibrary.fail()\nend");
    Function fn = rt.vm.execute!Function("return function(mode)\nif mode == 'wait' then task.wait() end\n"
            ~ "if mode == 'loop' then while true do end end\nrefuse()\nend", "@project/made.luau");
    scope (exit)
        fn.release();

    void check(Task task, string source, uint line, string code, size_t frames)
    {
        foreach (_; 0 .. 3)
            rt.step(rt.now + 1, 8);
        auto found = task.diagnostic;
        enforce(task.status == TaskStatus.failed && found.source == source
                && found.line == line && found.code == code,
                found.source ~ " " ~ found.message ~ "\n" ~ found.trace);
        size_t count;
        foreach (frame; found.trace.lineSplitter)
            ++count;
        enforce(count == frames && !found.trace.canFind("@std"), found.trace);
    }

    auto root = rt.context;
    check(root.schedule(fn, "now"), "@project/made.luau", 4, "refused", 1);
    check(root.schedule(fn, "wait"), "@project/made.luau", 4, "refused", 1);
    check(root.schedule(fn, "loop"), "@project/made.luau", 3, "timeout", 1);
    check(root.startModule("@project/entry"), "@project/entry.luau", 3, "argument", 1);
    check(root.startModule("@project/caller"), "@project/library.luau", 2, "runtime", 2);
    check(rt.context.start("\ntask.wait(-1)", "@project/direct.luau"),
            "@project/direct.luau", 2, "argument", 1);
    check(rt.context.start("\n\nlocal ok, reason = pcall(refuse)\nerror(reason)",
            "@project/again.luau"), "@project/again.luau", 4, "refused", 1);

    // A trace that the host wrote needs no particular form.
    auto foreign = rt.context.start("foreign()", "@project/foreign.luau");
    rt.step(rt.now, 8);
    enforce(foreign.diagnostic.source == "elsewhere" && !foreign.diagnostic.line);

    Diagnostic[] seen;
    rt.errorSink = (Diagnostic failure) { seen ~= failure; };
    rt.context.start(
            "local s = require('@std/signal').new()\ns.event:connect(function()\nrefuse()\nend)\n" ~ "s:emit()",
            "@project/listener.luau");
    rt.step(rt.now, 8);
    enforce(seen.length == 1 && seen[0].source == "@project/listener.luau" && seen[0].line == 3);
}

// Only the importers of a restricted module reach it, and only while they load.
unittest
{
    import std.algorithm : canFind;
    import std.exception : assertThrown, enforce;

    ManualBinding secret;
    secret.declaration = Declaration.function_("secret", apiType!int);
    secret.invoke = (CallContext call) { call.append(7); };

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.registerModule("@native/shop/host", [secret]);
    rt.addModule("@std/shop/parts.luau", "return { name = 'parts' }");
    rt.addModule("@native/shop.luau", `
        local host, parts = require("./shop/host"), require("@std/shop/parts")
        assert(require("@project/helper")())
        return {
            secret = host.secret(),
            name = parts.name,
            later = function() return require("@std/shop/parts") end,
            run = function(fn, value) return fn(value) end,
        }`);
    rt.addModule("@project/other.luau", "return require('@native/shop/host')");
    // Neither a function of an importer while another module loads, nor another one while an importer loads.
    rt.addModule("@project/lends.luau", "return not pcall(require('@native/shop').later)");
    rt.addModule("@project/helper.luau",
            "return function() return not pcall(require, '@std/shop/parts') end");
    rt.restrictModule("@native/shop/host", "@native/shop");
    rt.restrictModule("@std/shop/parts", "@native/shop");
    assertThrown!LuauException(rt.restrictModule("@std/shop/parts", "@native/shop"));
    assertThrown!LuauException(rt.restrictModule("@native/shop", "@native/shop"));
    assertThrown!LuauException(rt.restrictModule("@native/missing", "@native/shop"));
    assertThrown!LuauException(rt.restrictModule("@native/shop", "@native/missing"));

    void fails(string source)
    {
        auto ctx = rt.context.child();
        scope (exit)
            ctx.close();
        auto task = ctx.start(source, "@project/curious.luau");
        rt.step(0, 8);
        // Nothing tells a hidden module from a missing one.
        enforce(task.status == TaskStatus.failed && task.diagnostic.kind == Failure.moduleLoad
                && task.diagnostic.message.canFind("Module not found: @"), task.diagnostic.message);
    }

    fails("require('@native/shop/host')");
    fails("require('@std/shop/parts')");
    fails("require('@native/shop/hosts')");
    fails("require('@project/other')");
    auto task = rt.context.start(`
        local shop = require("@native/shop")
        assert(shop.secret == 7 and shop.name == "parts" and require("@project/lends"))
        -- An importer has the right only while it loads, so nobody borrows it afterwards.
        assert(not pcall(shop.later))
        assert(not pcall(shop.run, require, "@native/shop/host"))
    `, "@project/main.luau");
    rt.step(1, 8);
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
    // The host can import everything.
    auto parts = rt.importModule!Table("@std/shop/parts");
    parts.release();

    auto files = rt.analysisFiles;
    enforce("native/shop/host.luau" !in files && "std/shop/parts.luau" !in files
            && "native/shop.luau" in files);
    enforce(!rt.vm.api.json.canFind("secret") && !rt.vm.api.markdown.canFind("secret"));
    assertThrown!LuauException(rt.vm.api.moduleStub("@native/shop/host"));
    assertThrown!LuauException(rt.restrictModule("@project/other",
            "@native/shop"), "The catalog is closed");
}

// The host reports a failure at a line of its choice.
unittest
{
    import std.exception : enforce;

    Diagnostic[] seen;
    RuntimeOptions options;
    options.errorSink = (Diagnostic failure) { seen ~= failure; };
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    auto ctx = rt.context.child();
    ctx.report(LuauException.at("@project/shop.luau", 12, Failure.argument,
            "button has no onClik", "shop"));
    enforce(seen.length == 1);
    Diagnostic failure = seen[0];
    enforce(failure.source == "@project/shop.luau" && failure.line == 12 && failure.code == "shop"
            && failure.kind == Failure.argument && failure.message == "button has no onClik"
            && failure.trace == "@project/shop.luau:12" && failure.contextId > 0 && !failure.taskId);

    // The failure of a call keeps the place that the VM found.
    auto broken = rt.vm.load(compile("local a = 1\nerror('no')", "@project/broken.luau"));
    try
        broken.call();
    catch (LuauException caught)
        ctx.report(caught);
    broken.release();
    enforce(seen.length == 2 && seen[1].source == "@project/broken.luau" && seen[1].line == 2);
    enforce(!ctx.closed && ctx.idle);
}

// The host does something at the end of each step, and what it queues still runs in the same step.
unittest
{
    import std.algorithm : canFind;
    import std.conv : to;
    import std.exception : enforce;

    string[] order, failures;
    RuntimeOptions options;
    options.vm.logSink = (string line) { order ~= line; };
    options.errorSink = (Diagnostic failure) { failures ~= failure.message; };
    options.vm.nativeErrorSink = (Exception failure) {
        failures ~= "native " ~ failure.msg;
    };
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    Function show = rt.vm.load(compile("return function(text) print(text) end",
            "@project/show.luau")).call!Function();
    int queued, left;
    rt.onStepEnd((bool drained) {
        order ~= drained ? "end" : "cut";
        if (queued)
        {
            queued--;
            rt.context.schedule(show, "more");
        }
        return left-- > 0;
    });

    rt.step(0, 8);
    enforce(order == ["end"], "A step without tasks has an end too");
    order = null;
    rt.step(0, 0);
    enforce(order == [], "A poll has none");

    rt.context.start("print('a') task.defer(function() print('b') end)", "@project/a.luau");
    queued = 2;
    rt.step(1, 8);
    enforce(order == ["a", "end", "more", "end", "more", "end"], order.to!string);
    order = null;
    rt.step(2, 8);
    enforce(order == ["b", "end"], order.to!string);

    // A budget that ends first says so, and a queued task waits for the next step.
    order = null;
    foreach (text; ["1", "2", "3"])
        rt.context.schedule(show, text);
    queued = 1;
    rt.step(3, 2);
    enforce(order == ["1", "2", "cut"], order.to!string);
    rt.step(4, 8);
    enforce(order == ["1", "2", "cut", "3", "more", "end"], order.to!string);

    // Something left over keeps the host awake until the next step.
    left = 1;
    enforce(rt.pause(5) == Duration.max);
    rt.step(5, 8);
    enforce(rt.hasImmediateWork && rt.pause(5) == Duration.zero);
    rt.step(6, 8);
    enforce(!rt.hasImmediateWork && rt.pause(6) == Duration.max);

    // Its calls into the VM are limited, cannot wait and cannot start tasks. A failure ends nothing.
    auto endless = rt.vm.load(compile("while true do end", "@project/endless.luau"));
    auto waits = rt.vm.load(compile("task.wait(1)", "@project/waits.luau"));
    auto spawns = rt.vm.load(compile("task.spawn(print, 'never')", "@project/spawns.luau"));
    void delegate() next;
    rt.onStepEnd((bool) {
        auto action = next;
        next = null;
        if (action)
            action();
        return false;
    });
    StepBudget budget = {resumes: 8, perResume: 20.msecs};
    void delegate()[] mistakes = [
        { endless.call(); }, { waits.call(); }, { spawns.call(); },
        { throw new Exception("host"); }
    ];
    immutable start = MonoTime.currTime;
    foreach (action; mistakes)
    {
        next = action;
        rt.step(7, budget);
    }
    enforce(MonoTime.currTime - start < 1000.msecs,
            "The limit is the one of the step, not of the VM");
    enforce(failures.length == 4 && failures[0].canFind("deadline")
            && failures[3] == "native host", failures.to!string);
    order = null;
    rt.context.schedule(show, "alive");
    rt.step(8, 8);
    enforce(order == ["alive", "end"], order.to!string);

    // A context that ends there is gone after the step.
    auto brief = rt.context.child();
    next = { brief.close(); };
    rt.step(9, 8);
    enforce(brief.closed);
}

// A context accounts for its tasks and for the ones of its descendants, also after their end.
unittest
{
    import core.thread : Worker = Thread;
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.vm.registerFunction("busy", (int time) { Worker.sleep(time.msecs); });
    auto parent = rt.context.child(), child = parent.child(), other = rt.context.child();
    auto leaf = child.child();
    enforce(parent.usage == ContextUsage.init);
    child.start("busy(3) task.wait() busy(1)", "child");
    leaf.start("busy(2)", "leaf");
    parent.start("task.wait() error('counts')", "parent");
    other.start("local x", "other");
    foreach (time; 0 .. 2)
        rt.step(time, 8);

    auto usage = parent.usage;
    enforce(child.usage.runs == 3 && leaf.usage.runs == 1 && usage.runs == 5);
    enforce(usage.longest >= 3.msecs && usage.total >= 6.msecs && usage.total >= usage.longest);
    enforce(child.usage.longest == usage.longest && leaf.usage.longest >= 2.msecs);
    enforce(leaf.usage.total + 4.msecs <= child.usage.total);
    enforce(other.usage.runs == 1 && rt.context.usage.runs == 6);

    // Nothing counts twice, before or after the end.
    immutable ended = child.usage;
    child.close();
    enforce(parent.usage == usage && child.usage == ended);

    // A context that closes itself has already counted its last run.
    auto brief = parent.child();
    ContextUsage last;
    brief.onClose(() nothrow{
        try
            last = brief.usage;
        catch (Exception)
        {
        }
    });
    brief.closeWhenIdle();
    brief.start("local x", "brief");
    rt.step(2, 8);
    enforce(brief.closed && brief.usage.runs == 1 && parent.usage.runs == 6);
    parent.close();
    enforce(rt.context.usage.runs == 7);
}

// Random work of every kind leaves nothing behind and never exceeds a limit. The seeds are fixed and
// no decision depends on the clock of the machine.
unittest
{
    import core.time : hours;
    import std.algorithm : canFind, remove;
    import std.conv : to;
    import std.exception : enforce;
    import std.random : Random, uniform;

    static immutable pieces = [
        "task.wait(0)", "task.wait(pick(4))", "pcall(work, 1)",
        "pcall(work, 2)", "pcall(work, 3)",
        "local s = signal.new() s.event:connect(function() task.wait(1) end) s:emit(1)",
        "local s = signal.new() s.event:connect(function(n) if n > 0 then s:emit(n - 1) end end) s:emit(3)",
        "local s = signal.new() keep[1] = s task.spawn(function() s.event:wait(3) end) s:close()",
        "events(1):connect(function(v) if v > 3 then error('listener') end task.wait(0) end)",
        "local c = events(2):once(function() pcall(work, 1) end) if pick(2) == 0 then c:disconnect() end",
        "pcall(function() events(pick(3) + 1):wait(pick(3)) end)",
        "local t = task.spawn(function() task.wait(2) end) task.join(t)",
        "local t = task.delay(5, function() end) if pick(3) > 0 then task.cancel(t) end",
        "task.defer(function() pcall(work, 1) end)",
        "keep[pick(7) + 1] = events(3).connect", "table.clear(keep)", "error({})",
        "own()", "leave()", "task.checkpoint()", "coroutine.yield()",
        "pcall(coroutine.wrap(function() task.wait() end))",
        "task.cancel(task.spawn(function() end))",
        "local function deep(n) if n > 0 then return deep(n - 1) + 1 end task.wait(pick(3)) return 0 end deep(120)",
        "for size = 8, 2048, 24 do pcall(table.create, size, size) keep[pick(7) + 1] = buffer.create(size * 8) end",
        "local all for size = 2048, 1, -8 do while pcall(function() all = { all, buffer.create(size) } end) do end end"
    ];

    void world(uint seed)
    {
        auto generator = Random(seed);
        int pick(int count)
        {
            return uniform(0, count, generator);
        }

        RuntimeOptions options;
        options.maxPending = 2 + pick(18);
        options.maxTasks = 60;
        options.maxTimers = 30;
        options.maxQueuedEvents = 40;
        options.maxConnections = 50;
        options.maxContexts = 12;
        options.vm.limits.deadline = 1.hours;
        options.operationTimeout = pick(2) ? 1.hours : Duration.max;
        options.vm.limits.vmBytes = 1 << 20;
        if (pick(2))
            options.vm.limits.vmBytes = (790 + pick(200)) << 10;
        if (pick(2))
            options.vm.limits.references = 60 + pick(60);
        auto rt = new Runtime(options);
        scope (exit)
            rt.close();

        double now = 0;
        Completion!int[] owed;
        auto gates = [new Gate(2, 3), new Gate(1, 1)];
        Signal!int[3] signals;
        Context[] contexts;
        Task[] tasks;
        int opened, released;
        rt.addModule("@project/keep.luau", "return {}");
        rt.vm.registerFunction("pick", &pick);
        rt.vm.registerFunction("work", (Completion!int done, int kind) {
            if (kind == 3)
                done.succeed(3);
            else if (!done.start({ owed ~= done; }, gates[0 .. kind]) && pick(2))
                done.fail("Full", "busy");
        });
        rt.vm.registerFunction("events", (int number) {
            Signal!int* signal = &signals[number - 1];
            if (!*signal)
            {
                *signal = rt.context.newSignal!int();
                if (number > 1)
                    signal.closeWhenAbandoned();
                signal.onClose(() nothrow{ *signal = null; });
            }
            return *signal;
        });
        rt.vm.registerFunction("own", () {
            rt.executionOwner.own({ ++released; });
            ++opened;
        });
        rt.vm.registerFunction("leave", () {
            if (rt.executionOwner !is rt.context)
                rt.executionOwner.close();
        });
        // At the end the heap can be too full to load anything.
        auto keep = rt.importModule!Table("@project/keep");
        Function clear = rt.vm.execute!Function(
                "return function(kept) table.clear(kept) end", "clear");
        immutable handles = rt.vm.referenceCount;

        void answer()
        {
            Completion!int done = owed[0];
            owed = owed[1 .. $];
            if (pick(2))
                done.succeed(1);
            else
                done.fail("Broken");
        }

        void start()
        {
            if (!rt.canSchedule(1, true))
                return;
            Context context = pick(4) && contexts.length
                ? contexts[pick(cast(int)$)] : rt.context.child();
            if (context.closed)
                return;
            if (!contexts.canFind!"a is b"(context))
                contexts ~= context;
            if (pick(2))
                context.closeWhenIdle();

            auto source = "local signal, keep = require('@std/signal'), require('@project/keep')\n";
            foreach (_; 0 .. 1 + pick(5))
                source ~= "do " ~ pieces[pick(cast(int)$)] ~ " end\n";
            try
                tasks ~= context.start(source, "random");
            catch (LuauException refused)
                enforce(refused.diagnostic.kind == Failure.limit, refused.msg);
        }

        foreach (_; 0 .. 100)
        {
            switch (pick(14))
            {
            case 0: .. case 4:
                start();
                break;
            case 5:
                if (owed.length)
                    answer();
                break;
            case 6:
                if (tasks.length)
                    tasks[pick(cast(int)$)].cancel();
                break;
            case 7:
                if (tasks.length)
                    tasks[pick(cast(int)$)].cancellation.request();
                break;
            case 8:
                foreach (Signal!int signal; signals)
                    if (signal)
                        try
                            signal.emit(pick(5));
                        catch (LuauException refused)
                            enforce(refused.diagnostic.kind == Failure.limit, refused.msg);
                break;
            case 9:
                rt.collect();
                break;
            case 10:
                if (contexts.length)
                {
                    immutable at = pick(cast(int) contexts.length);
                    contexts[at].close();
                    contexts = contexts.remove(at);
                }
                break;
            case 11:
                rt.expireOperations(MonoTime.currTime + 2.hours, MonoTime.max);
                break;
            default:
            }

            rt.step(now += 0.5, StepBudget(pick(40), 1.hours));
            auto stats = rt.stats;
            enforce(stats.tasks <= options.maxTasks && stats.timers <= options.maxTimers
                    && stats.queuedEvents <= options.maxQueuedEvents
                    && stats.connections <= options.maxConnections && stats.contexts <= options.maxContexts
                    && stats.pendingOperations + stats.abandonedOperations <= options.maxPending);
            enforce(gates[0].running <= 2 && gates[0].queued <= 3
                    && gates[1].running <= 1 && gates[1].queued <= 1);
            enforce(stats.waitingTasks <= stats.tasks
                    && stats.ready <= stats.tasks && rt.idleExecutors <= 64);
        }

        foreach (Context context; contexts)
            context.close();
        foreach (Task task; tasks)
            task.cancel();
        while (rt.stats.pendingOperations || rt.stats.abandonedOperations || rt.stats.tasks)
        {
            while (owed.length)
                answer();
            rt.step(now += 10, 1000);
        }
        foreach (Signal!int signal; signals)
            if (signal)
                signal.close();
        clear.call(keep);
        foreach (_; 0 .. 2)
            rt.collect();
        rt.step(now += 10, 1000);

        auto stats = rt.stats;
        enforce(!stats.connections && !stats.waiters && !stats.timers
                && !stats.queuedOperations && !stats.queuedEvents && !stats.queuedBytes
                && stats.contexts == 1 && !rt.cleanupFailures, stats.to!string);
        enforce(!gates[0].running && !gates[1].running && !gates[0].queued && opened == released);
        enforce(!rt.hasImmediateWork && rt.pause(now) == Duration.max);
        enforce(rt.vm.referenceCount == handles, "Handles left behind");
        enforce(rt.context.usage.runs >= stats.completed + stats.failed);
    }

    foreach (int seed; 1 .. 41)
        try
            world(seed);
        catch (Exception failure)
            throw new Exception("Seed " ~ seed.to!string ~ ": " ~ failure.msg);
}

// A library in Luau arrives with its first import. tests/project/test_json.luau covers what it does.
unittest
{
    import std.exception : enforce;

    string[] lines;
    RuntimeOptions options;
    options.vm.logSink = (line) { lines ~= line; };
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    immutable modules = rt.stats.modules;
    auto idle = rt.context.start("return", "idle");
    rt.step(0, 1);
    // It costs nothing before the first import, and nothing of the limits.
    enforce(rt.precompiled("@std/json") is null && modules == 1);

    auto task = rt.context.start(`
        local json = require("@std/json")
        assert(json.encode(json.decode('{"list":[1,null,{}]}')) == '{"list":[1,null,{}]}')
        print(json.null, json.decode("[null]")[1], json.object({}), {}) local ok, reason = pcall(json.decode, "[1,\n]")
        assert(not ok and typeof(reason) == "HostError" and reason.code == "json")
        json.decode("nothing")`, "@project/json.luau");
    rt.step(1, 1);
    enforce(lines == ["null\tnull\ttable\ttable"]);
    // The failure points at the script, not at the library.
    enforce(task.diagnostic.kind == Failure.argument && task.diagnostic.code == "json"
            && task.diagnostic.source == "@project/json.luau"
            && task.diagnostic.line == 6, task.diagnostic.message ~ task.diagnostic.trace);
    enforce(rt.precompiled("@std/json") is null && rt.stats.loadedModules == 2);
    enforce(rt.stats.modules == modules);
}

// A refused module or import names what it was about.
unittest
{
    import std.algorithm : canFind;
    import std.exception : collectException, enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    void refused(string expected, lazy void work)
    {
        LuauException failure = collectException!LuauException(work);
        enforce(failure && failure.msg.canFind(expected), failure ? failure.msg : expected);
    }

    rt.addModule("@project/shop.luau", "return 1");
    refused("Two sources for the module @project/shop", rt.addModule("@project/shop.luau", ""));
    refused("Two sources for the module @project/shop", rt.addModule("@project/shop/init.luau", ""));
    refused("@project/shop and @project/Shop differ only in case",
            rt.addModule("@project/Shop.luau", ""));
    refused(`Invalid name "a b" in the module @project/a b.luau`,
            rt.addModule("@project/a b.luau", ""));
    refused("A module lives below @std, @native or @project: @other/a.luau",
            rt.addModule("@other/a.luau", ""));
    refused("Invalid, reserved or duplicate alias std", rt.addAlias("std", "@project"));
    refused("A native module lives below @native: shop", rt.registerModule("shop", null));
    auto task = rt.context.start(`
        local function refused(expected, path)
            local ok, reason = pcall(require, path)
            assert(not ok and string.find(reason.message, expected, 1, true), tostring(reason))
        end
        assert(require("./shop") == 1)
        refused('Expected a relative or aliased path, such as "./shop"', "shop")
        refused("Module path escapes its root: ../shop", "../shop")
        refused('Invalid name "a b" in ./a b', "./a b")
        refused("Module not found: @project/none", "./none")
    `, "@project/main.luau");
    rt.step(0, 1);
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
    refused("The VM is sealed. Register @project/late.luau before the first load",
            rt.addModule("@project/late.luau", ""));

    // A closed context takes no work, whichever kind it is.
    auto closed = rt.context.child();
    closed.close();
    Function fn = rt.vm.execute!Function("return function() end", "fn");
    scope (exit)
        fn.release();
    refused("Context closed", closed.start("return", "late"));
    refused("Context closed", closed.schedule(fn));
    refused("Context closed", closed.startModule("@project/shop"));
    refused("Context closed", closed.newSignal!int());
    refused("Expected a cleanup delegate", rt.context.own(null));
    refused("Expected a check to run", rt.readOnly(null));
}

// A call that is answered when it returns to Luau does not cost its task a step, and neither does the end
// of a joined task. The task takes the next turn of the queue, so the others run in between.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    string log;
    rt.vm.registerFunction("log", (string text) { log ~= text; });
    rt.vm.registerFunction("answer", (Completion!int done, int value) {
        done.succeed(value + 1);
    });
    rt.vm.registerFunction("begin", (Completion!int done, int value) {
        done.start({ done.succeed(value * 2); });
    });
    rt.vm.registerFunction("refuse", (Completion!int done) {
        done.fail("Not now", "busy");
    });
    auto gate = new Gate(1);
    rt.vm.registerFunction("gated", (Completion!void done) {
        done.start({ done.succeed(); }, gate);
    });
    auto task = rt.context.start(q{
        local value = 0
        for _ = 1, 5 do value = answer(begin(value)) end
        assert(value == 31)
        local ok, reason = pcall(refuse)
        assert(not ok and reason.code == "busy")
        for _ = 1, 3 do gated() end
        local child = task.spawn(function() answer(1) log("c") end)
        assert(task.join(child) == "completed")
        log("j")
    }, "chain");
    auto result = rt.step(0, 100);
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
    // The first run, ten answers, a refusal, three places, two runs of the child and the join.
    enforce(result.resumed == 18 && !result.budgetExhausted && !result.pendingExternal && log == "cj");
    enforce(!gate.running && !rt.stats.pendingOperations && !rt.stats.queuedBytes);

    log = null;
    foreach (name; ["a", "b"])
        rt.context.start("for i = 1, 3 do log('" ~ name ~ "') answer(i) end", name);
    // A deferred task and a checkpoint wait for the next step.
    rt.context.start("task.defer(function() log('d') end) task.checkpoint() log('p') log('q')",
            "later");
    rt.step(1, 100);
    enforce(log == "ababab", log);
    rt.step(1, 100);
    enforce(log == "abababdpq", log);
}

// A script that never stops asking for ready answers leaves the step when its budget ends.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.vm.registerFunction("answer", (Completion!int done) { done.succeed(1); });
    foreach (body_; ["answer()", "task.join(task.spawn(function() end))"])
    {
        auto context = rt.context.child();
        scope (exit)
            context.close();
        auto endless = context.start("while true do " ~ body_ ~ " end", "endless");
        auto other = context.start("task.wait(0)", "other");
        auto counted = rt.step(rt.now, 50);
        enforce(counted.resumed == 50 && counted.budgetExhausted
                && endless.status != TaskStatus.failed);
        // A loaded machine can take all the time of one step away.
        foreach (_; 0 .. 100)
        {
            enforce(rt.step(rt.now, StepBudget(uint.max, 5.msecs)).budgetExhausted);
            if (other.status == TaskStatus.completed)
                break;
        }
        enforce(other.status == TaskStatus.completed);
        endless.cancel();
        enforce(endless.status == TaskStatus.cancelled);
    }
}

// Cancelling a task whose answer waits for its turn ends the operation once.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    int runs;
    rt.vm.registerFunction("answer", (Completion!int done) {
        ++runs;
        done.succeed(1);
    });
    auto task = rt.context.start("while true do answer() end", "answered");
    rt.step(0, 1);
    enforce(runs == 1 && task.status == TaskStatus.waiting && rt.stats.ready == 1);
    task.cancel();
    auto left = rt.stats;
    enforce(task.status == TaskStatus.cancelled && !left.pendingOperations
            && !left.abandonedOperations && !left.queuedBytes && !left.ready);
    enforce(rt.step(0, 10).resumed == 0 && runs == 1);
}

// The end of one overdue operation does not hide the limit of the others.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    Completion!int[] owed;
    string ended;
    rt.vm.registerFunction("work", (Completion!int done, int limit) {
        done.timeout = limit.msecs;
        done.start({ owed ~= done; });
    });
    rt.vm.registerFunction("ended", (string name) { ended ~= name; });
    foreach (size_t i, int limit; [60, 1, 30])
    {
        import std.conv : to;

        rt.context.start("local ok, reason = pcall(work, " ~ limit.to!string
                ~ ") assert(reason.code == 'timeout') ended('" ~ i.to!string ~ "')", "limited");
    }
    auto result = rt.step(0, 10);
    enforce(result.pending == 3);
    while (result.pending)
    {
        immutable pause = rt.pause(0);
        // Something is always due, however late this thread wakes up.
        enforce(pause <= 60.msecs);
        Thread.sleep(pause);
        result = rt.step(0, 10);
    }
    enforce(ended == "120" && rt.stats.abandonedOperations == 3);
    foreach (Completion!int operation; owed)
        enforce(!operation.succeed(1) && operation.cancelled == CancelReason.timedOut);
    rt.step(0, 10);
    enforce(!rt.stats.abandonedOperations);
}

// `canSchedule` is right at each limit, and false for good after the end.
unittest
{
    import std.exception : assertThrown, enforce;

    RuntimeOptions options;
    options.maxTasks = 3;
    options.maxContexts = 3;
    auto rt = new Runtime(options);
    enforce(rt.canSchedule(3, true) && !rt.canSchedule(4) && rt.canSchedule(0));
    auto first = rt.context.child();
    first.start("task.wait(9)", "first");
    enforce(rt.canSchedule(2, true) && !rt.canSchedule(3));
    auto second = rt.context.child();
    enforce(!rt.canSchedule(1, true) && rt.canSchedule(2));
    assertThrown!LuauException(rt.context.child());
    second.start("task.wait(9)", "second");
    second.start("task.wait(9)", "third");
    enforce(!rt.canSchedule(1) && rt.canSchedule(0));
    assertThrown!LuauException(second.start("", "fourth"));
    second.close();
    enforce(rt.canSchedule(2, true) && !rt.canSchedule(3, true));
    rt.close();
    enforce(!rt.canSchedule(0) && !rt.canSchedule(1, true));
}

// A decision that tried to have an effect is refused alone. The next one starts clean.
unittest
{
    import std.exception : collectException, enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    int effects;
    rt.vm.registerFunction("act", () { ++effects; });
    Function guilty = rt.vm.execute!Function(
            "return function() pcall(act) return true end", "guilty");
    Function clean = rt.vm.execute!Function("return function(answer) return answer end", "clean");
    scope (exit)
    {
        guilty.release();
        clean.release();
    }
    foreach (_; 0 .. 2)
    {
        LuauException refused = collectException!LuauException(rt.decide(guilty));
        enforce(refused && refused.diagnostic.kind == Failure.permission && !effects);
        enforce(rt.decide(clean, true) && !rt.decide(clean, false));
    }
    guilty.call();
    enforce(effects == 1);

    // Work of the scheduler is an effect too, and a refused step leaves every task alone.
    auto waiting = rt.context.start("act()", "waiting");
    foreach (work; [
        () { rt.step(1, 8); }, () { rt.context.start("act()", "refused"); }
    ])
    {
        LuauException refused = collectException!LuauException(rt.readOnly(work));
        enforce(refused && refused.diagnostic.kind == Failure.permission);
        enforce(collectException!LuauException(rt.readOnly({
                    collectException!LuauException(work());
                })));
        enforce(waiting.status == TaskStatus.ready && rt.stats.tasks == 1
                && rt.stats.ready == 1 && rt.now == 0 && effects == 1);
    }
    rt.step(0, 8);
    enforce(waiting.status == TaskStatus.completed && effects == 2);
}

// The sink is code of the host. The task that failed is over by then.
unittest
{
    import std.exception : enforce;

    RuntimeOptions options;
    Runtime rt;
    Signal!int changed;
    int reported, received;
    options.errorSink = (Diagnostic failure) {
        enforce(rt.executingTask is null && rt.executionOwner is null);
        changed.connect((int value) { received += value; });
        ++reported;
    };
    rt = new Runtime(options);
    scope (exit)
        rt.close();
    changed = rt.context.newSignal!int();
    rt.context.child().start("error('broken')", "broken");
    rt.step(0, 8);
    changed.emit(3);
    rt.step(1, 8);
    enforce(reported == 1 && received == 3);
}

// The host cannot collect while a step runs, wherever it tries.
unittest
{
    import std.exception : collectException, enforce;

    RuntimeOptions options;
    Runtime rt;
    LuauException[] refusals;
    options.errorSink = (Diagnostic failure) {
        refusals ~= collectException!LuauException(rt.collect());
    };
    rt = new Runtime(options);
    scope (exit)
        rt.close();
    rt.vm.registerFunction("collect", () {
        refusals ~= collectException!LuauException(rt.collect());
    });
    auto calling = rt.context.start("collect()", "calling");
    auto failing = rt.context.start("error('seen by the sink')", "failing");
    rt.step(0, 10);
    enforce(calling.status == TaskStatus.completed && failing.status == TaskStatus.failed);
    enforce(refusals.length == 2 && refusals[0] && refusals[1]);
    enforce(refusals[1].msg == "Collection requested during step");
    rt.collect();
}

version (unittest)
{
    /// The kinds of members that a type of either ownership has.
    private mixin template Members()
    {
        @Expose int field = 1;
        @Expose @ReadOnly int fixed = 2;
        private int stored = 3;

        @Expose @property int accessor()
        {
            return stored;
        }

        @Expose @property void accessor(int value)
        {
            stored = value;
        }

        @Expose int method(int value)
        {
            return stored + value;
        }

        @Expose string overloaded(int value)
        {
            return "number";
        }

        @Expose string overloaded(string value)
        {
            return "text";
        }

        @Expose void later(Completion!int done, int value)
        {
            done.succeed(stored * value);
        }

        @Expose void either(Completion!string done, int value)
        {
            done.succeed("late number");
        }

        @Expose string either(string value)
        {
            return "text";
        }

        @Expose static int fixedSum(int first, int second)
        {
            return first + second;
        }

        @Expose static string sorted(int value)
        {
            return "number";
        }

        @Expose static string sorted(string value)
        {
            return "text";
        }

        @Expose static void fetch(Completion!int done, int value)
        {
            done.succeed(-value);
        }
    }

    @ScriptClass(Ownership.hostOwned) private class Engine
    {
        mixin Members;
    }

    @ScriptClass(Ownership.hostOwned) private final class Turbine : Engine
    {
        @Expose int blades = 12;
        @Expose Weight load = Weight(4);
    }

    @ScriptClass(Ownership.scriptOwned) private final class Crate
    {
        mixin Members;

        @Constructor this()
        {
        }

        @Constructor this(int value)
        {
            stored = value;
        }
    }

    @ScriptValue private struct Weight
    {
        @Expose int field = 1;
        private int stored = 3;

        @Constructor static Weight make(int value)
        {
            return Weight(1, value);
        }

        @Expose @property int accessor()
        {
            return stored;
        }

        @Expose int method(int value) const
        {
            return stored + value;
        }

        @Expose string overloaded(int value)
        {
            return "number";
        }

        @Expose string overloaded(string value)
        {
            return "text";
        }

        @Expose void later(Completion!int done, int value)
        {
            done.succeed(stored * value);
        }

        @Expose void either(Completion!string done, int value)
        {
            done.succeed("late number");
        }

        @Expose string either(string value)
        {
            return "text";
        }

        @Expose static int fixedSum(int first, int second)
        {
            return first + second;
        }

        @Expose static string sorted(int value)
        {
            return "number";
        }

        @Expose static string sorted(string value)
        {
            return "text";
        }

        @Expose static void fetch(Completion!Weight done, int value)
        {
            done.succeed(Weight(1, value));
        }
    }

    private Weight heavier(Weight first, Weight second)
    {
        return Weight(1, first.stored + second.stored);
    }

    @ScriptClass(Ownership.scriptOwned) private final class Valve : NominalObject
    {
        private VM home;
        private int stored = 3;

        this(VM home)
        {
            this.home = home;
        }

        VM bindingVM()
        {
            return home;
        }

        ulong bindingKey() const nothrow @nogc
        {
            return 1;
        }

        string bindingType()
        {
            return "Valve";
        }
    }

    /// The members of a shape, whose receiver is a parameter.
    private final class ValveMembers
    {
        @Expose @property int accessor(Valve valve)
        {
            return valve.stored;
        }

        @Expose @property void accessor(Valve valve, int value)
        {
            valve.stored = value;
        }

        @Expose @property int fixed(const Valve valve)
        {
            return 2;
        }

        @Expose int method(Valve valve, int value)
        {
            return valve.stored + value;
        }

        @Expose string overloaded(Valve valve, int value)
        {
            return "number";
        }

        @Expose string overloaded(Valve valve, string value)
        {
            return "text";
        }

        @Expose void later(Completion!int done, Valve valve, int value)
        {
            done.succeed(valve.stored * value);
        }

        @Expose void either(Completion!string done, Valve valve, int value)
        {
            done.succeed("late number");
        }

        @Expose string either(Valve valve, string value)
        {
            return "text";
        }

        @Expose static int shared_(Valve valve, int value)
        {
            return value;
        }
    }

    /// The functions of a module, or free ones.
    private mixin template Functions()
    {
        @Expose int method(int value)
        {
            return value + 3;
        }

        @Expose string overloaded(int value)
        {
            return "number";
        }

        @Expose string overloaded(string value)
        {
            return "text";
        }

        @Expose void later(Completion!int done, int value)
        {
            done.succeed(value * 3);
        }

        @Expose void either(Completion!string done, int value)
        {
            done.succeed("late number");
        }

        @Expose string either(string value)
        {
            return "text";
        }
    }

    private final class Toolbox
    {
        mixin Functions;

        @Expose static int fixedSum(int first, int second)
        {
            return first + second;
        }
    }

    private struct Tools
    {
    static:
        mixin Functions;
        @Expose enum limit = 5;
        @Expose immutable origin = Weight(4);

        // Without @Expose, whatever a name stands for stays out of the module.
        alias Count = int;
        alias Heavy = Weight;
        interface Shape
        {
        }

        struct Plain
        {
        }

        T same(T)(T value)
        {
            return value;
        }

        @Expose enum Lever
        {
            up,
            down
        }

        @Expose @ScriptValue struct Load
        {
            @Expose int size;

            @Constructor this(int size)
            {
                this.size = size;
            }

            @Expose int method(int value)
            {
                return size + value;
            }
        }
    }
}

// Every kind of member works on every owner that accepts it.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    auto vm = rt.vm;
    vm.register!(Engine, Turbine, Crate, Weight, Valve)();
    vm.registerOperator!(Weight, heavier)("__add");
    vm.registerShape!Valve("Valve", "", null, new ValveMembers);
    vm.exportType!Engine();
    vm.exportType!Crate();
    vm.exportType!Weight();
    vm.registerFunction!(Tools.method)();
    vm.registerFunction!(Tools.overloaded)();
    vm.registerFunction!(Tools.later)();
    vm.registerFunction!(Tools.either)();
    rt.registerModule("@native/toolbox", new Toolbox);
    rt.registerModule!Tools("@native/tools");
    vm.setGlobal("engine", new Engine);
    vm.setGlobal("turbine", new Turbine);
    vm.registerFunction("valve", () => new Valve(vm));
    auto task = rt.context.start(q{
        local function calls(owner)
            assert(owner:method(1) == 4 and owner:later(2) == 6)
            assert(owner:overloaded(1) == "number" and owner:overloaded("a") == "text")
            assert(owner:either(1) == "late number" and owner:either("a") == "text")
        end
        local function writes(owner)
            owner.accessor = 5
            assert(owner.accessor == 5 and owner:method(1) == 6)
            owner.accessor = 3
            assert(not pcall(function() owner.fixed = 1 end) and owner.fixed == 2)
        end
        local function statics(namespace)
            assert(namespace.fixedSum(1, 2) == 3)
            assert(namespace.sorted(1) == "number" and namespace.sorted("a") == "text")
        end
        for _, owner in { engine, turbine, Crate.new() } do
            calls(owner)
            writes(owner)
            owner.field = 7
            assert(owner.field == 7)
        end
        turbine.load = Weight.new(turbine.load.field)
        assert(turbine.load.accessor == 4)
        assert(turbine.blades == 12 and Crate.new(8).accessor == 8)
        statics(Engine)
        statics(Crate)
        assert(Engine.fetch(2) == -2 and Crate.fetch(2) == -2)

        local weight = Weight.new(3)
        calls(weight)
        statics(Weight)
        assert(weight.field == 1 and weight.accessor == 3 and Weight.fetch(6).accessor == 6)
        assert((weight + weight).accessor == 6)
        assert(not pcall(function() weight.accessor = 1 end))

        local shaped = valve()
        calls(shaped)
        writes(shaped)
        assert(shaped:shared_(9) == 9)

        local toolbox, tools = require("@native/toolbox"), require("@native/tools")
        for _, functions in { toolbox, tools, {
            method = method, overloaded = overloaded, later = later, either = either
        } } do
            assert(functions.method(1) == 4 and functions.later(2) == 6)
            assert(functions.overloaded(1) == "number" and functions.overloaded("a") == "text")
            assert(functions.either(1) == "late number" and functions.either("a") == "text")
        end
        assert(toolbox.fixedSum(1, 2) == 3)
        local published = 0
        for _ in tools do
            published += 1
        end
        assert(published == 8 and tools.same == nil and tools.Plain == nil)
        assert(tools.limit == 5 and tools.origin.field == 4 and tools.Lever.up == "up")
        assert(tools.Load.new(6):method(1) == 7)
    }, "members");
    rt.step(0, 100);
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
    enforce(vm.api.definitions.length && vm.api.json.length && vm.api.markdown.length);
}

// Every template of a runtime and of its contexts compiles and works from the side of the host.
unittest
{
    import std.exception : enforce;

    auto rt = new Runtime;
    scope (exit)
        rt.close();
    auto vm = rt.vm;
    vm.register!Weight();
    vm.exportType!Weight();
    auto manual = Declaration.function_("manual", apiType!Weight,
            Parameter("weight", apiType!Weight));
    manual.suspends = true;
    vm.registerFunction(manual, (CallContext call) {
        auto weight = call.argument(0).read!Weight;
        call.suspend!Weight((done) { done.succeed(weight); });
    });
    manual.name = "pause";
    manual.type = apiType!void;
    vm.registerFunction(manual, (CallContext call) {
        call.suspend!void((done) { done.succeed(); });
    });
    rt.addModule("@project/entry.luau", q{
        return function(weight, text) assert(weight.accessor == 3 and text == "a") end
    });
    rt.addModule("@project/weight.luau", "return Weight.new(5)");
    rt.addModule("@project/table.luau", "return { 1, 2 }");

    auto context = rt.context;
    auto run = context.references.keep(vm.execute!Function(`
        return function(weight, list)
            assert(weight.accessor == 3 and #list == 2 and manual(weight).accessor == 3)
            assert(select("#", pause(weight)) == 0)
        end
    `, "run"));
    auto none = context.references.keep(
            vm.execute!Function("return function() return true end", "none"));
    auto heavy = context.references.keep(vm.execute!Function(
            "return function(weight, least) return weight.field > least end", "heavy"));
    auto tasks = [
        context.schedule(run, Weight(1, 3), [1, 2]), context.schedule(none),
        context.startModule("@project/entry", Weight(1, 3), "a")
    ];
    rt.step(0, 10);
    foreach (Task task; tasks)
        enforce(task.status == TaskStatus.completed, task.diagnostic.message);

    enforce(rt.decide(none) && rt.decide(heavy, Weight(2), 1) && !rt.decide(heavy, Weight(2), 2));
    enforce(rt.importModule!Weight("@project/weight").stored == 5);
    Table table = rt.importModule!Table("@project/table");
    enforce(table.get!int(2) == 2);
    table.release();

    int plain, total;
    auto empty = context.newSignal();
    Signal!(Weight, string, int[]) full = context.newSignal!(Weight, string, int[])();
    empty.connect(() { ++plain; });
    full.connect((weight, text, list) {
        total += weight.stored + cast(int)(text.length + list.length);
    });
    empty.emit();
    full.emit(Weight(1, 3), "ab", [1]);
    enforce(empty.emitBounded(4).length == 1);
    enforce(full.emitBounded(4, Weight(1, 1), "", null).length == 1);
    rt.step(1, 10);
    enforce(plain == 2 && total == 7);
}
