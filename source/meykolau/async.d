module meykolau.async;

import meykolau.vm : Continuation, Waker;
import meykolau.schema : AsyncBinding;
import meykolau.compiler : checkText, clip, Failure, LuauException, require;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : Duration, MonoTime, msecs;
import std.algorithm : canFind, countUntil, max, remove;

/// Why nobody waits for an operation anymore. Only `none` converts to false.
enum CancelReason
{
    none,
    /// The task or its context ended.
    cancelled,
    /// `Completion.timeout` ran out.
    timedOut,
    /// The runtime closed.
    closed
}

/// A limit on the operations of one runtime that run at the same time. See `Completion.start`.
///
/// It belongs to the thread of the runtime. The host decides what it stands for, such as a service,
/// a user or a script, and keeps one gate for each.
final class Gate
{
    private uint limit, room, used, waiting, claimed;
    private Mailbox home;

    /// At most `concurrent` operations run. Up to `queued` more wait for a place in order, and the
    /// next one is refused.
    this(uint concurrent, uint queued = 0)
    {
        require(concurrent > 0, Failure.argument, "A gate needs at least one place");
        limit = concurrent;
        room = queued;
    }

    /// Operations that started and whose worker has not answered.
    @property uint running() const
    {
        return used;
    }

    /// Operations that wait for a place.
    @property uint queued() const
    {
        return waiting;
    }
}

/// A script waits this long at most, or `Duration.max` for no limit. The bound of `Limits.deadline`
/// also keeps the sum with the clock in range.
package(meykolau) void requireTimeout(Duration value)
{
    require(value > Duration.zero && (value <= int.max.msecs
            || value == Duration.max), Failure.argument, "Invalid operation timeout");
}

/// Answers from any thread for the owner of a scheduler, and the operations that wait for a gate.
package(meykolau) final class Mailbox
{
    Mutex lock;
    // The lock guards this group and the links of every operation.
    bool attached = true;
    size_t charged, peak;
    private Pending first, last;

    immutable size_t limit;
    private Waker wake;

    // The rest belongs to the owner thread.
    private Thread owner;
    private Pending[] line;
    /// A place became free, or a claim on one ended.
    private bool freed;

    this(size_t limit, Waker wake)
    {
        this.limit = limit;
        this.wake = wake;
        owner = Thread.getThis();
        lock = new Mutex;
    }

    size_t[2] usage()
    {
        synchronized (lock)
            return [charged, peak];
    }

    bool ready()
    {
        if (freed && line.length)
            return true;
        synchronized (lock)
            return first !is null;
    }

    size_t queued() const
    {
        return line.length;
    }

    /// Refuse every later answer.
    void detach()
    {
        synchronized (lock)
            attached = false;
    }

    /// Take the oldest answer and give its places back.
    Pending pop()
    {
        Pending next;
        synchronized (lock)
        {
            next = first;
            if (next)
                unlink(next);
        }
        if (next)
            next.leave();
        return next;
    }

    /// Take the answer of this operation if it has arrived, and give its places back.
    bool claim(Pending operation)
    {
        synchronized (lock)
        {
            if (!operation.linked)
                return false;
            unlink(operation);
        }
        operation.leave();
        return true;
    }

    /// Start the operations that fit now, at least one of them and no other after `end`. One that
    /// still waits keeps a claim on each of its gates, so a later one never takes the place that
    /// it needs.
    void advance(MonoTime end, scope void delegate(Pending, Exception) failed)
    {
        freed = false;
        while (auto next = takeEligible())
        {
            try
                next.launch();
            catch (Exception failure)
                failed(next, failure);
            // A step whose answers used up the time still starts one, so the line always moves.
            if (MonoTime.currTime >= end)
            {
                freed = true;
                return;
            }
        }
    }

    // `launch` runs code of the host that can cancel others, so each search starts again.
    private Pending takeEligible()
    {
        Pending chosen;

        foreach (Pending operation; line)
        {
            // Expiration owns dismissal and timeout delivery. A due waiter cannot
            // start or reserve a place ahead of a live operation on another gate.
            if (operation.deadline != MonoTime.max && operation.deadline <= MonoTime.currTime)
                continue;
            bool fits = true;
            foreach (Gate gate; operation.gates)
                fits &= gate.used + gate.claimed < gate.limit;

            if (fits)
            {
                chosen = operation;
                break;
            }

            foreach (Gate gate; operation.gates)
                ++gate.claimed;
        }
        foreach (Pending operation; line)
            foreach (Gate gate; operation.gates)
                gate.claimed = 0;
        if (chosen)
            dismiss(chosen);
        return chosen;
    }

    private void enroll(Pending operation)
    {
        line ~= operation;
        foreach (Gate gate; operation.gates)
            ++gate.waiting;
    }

    private void dismiss(Pending operation)
    {
        line = line.remove(line.countUntil!"a is b"(operation));
        foreach (Gate gate; operation.gates)
            --gate.waiting;
    }

    private void append(Pending operation)
    {
        operation.previous = last;
        if (last)
            last.next = operation;
        else
            first = operation;
        last = operation;
        operation.linked = true;
    }

    private void unlink(Pending operation)
    {
        if (!operation.linked)
            return;
        if (operation.previous)
            operation.previous.next = operation.next;
        else
            first = operation.next;
        if (operation.next)
            operation.next.previous = operation.previous;
        else
            last = operation.previous;
        operation.previous = operation.next = null;
        operation.linked = false;
    }
}

/// One suspended call without the type of its result.
///
/// The owner thread moves it through its stages. A worker only answers, and what both sides
/// touch is guarded by the lock of the mailbox.
package(meykolau) abstract class Pending
{
    private enum Stage : ubyte
    {
        /// The binding runs. Nothing exists outside yet.
        opening,
        /// `start` refused it, and the binding can still answer.
        refused,
        /// Waits for a place.
        queued,
        /// The host owes an answer.
        started
    }

    /// Identity of the waiting task.
    package(meykolau) long task;
    private Stage stage;
    private Gate[] gates;
    private void delegate() work;
    private Duration allowance = Duration.max;
    /// When the wait is over, on the real clock.
    private MonoTime due = MonoTime.max;
    private void delegate(CancelReason) nothrow observer;

    private Mailbox channel;
    private Pending previous, next;
    private bool linked, answered, withdrawn, succeeded;
    private CancelReason reason;
    private Failure kind;
    private size_t charge;
    private string message, code;

    /// Continue the script with the result.
    package(meykolau) bool resume(Continuation task)
    {
        // The owner has taken the answer, so no other thread can reach it.
        scope (exit)
            settle();
        if (succeeded)
            return deliver(task);
        try
        {
            checkText(message);
            checkText(code);
        }
        catch (LuauException)
            return task.reject(Failure.argument, "Invalid completion value");
        return task.reject(kind, message, code);
    }

    /// Continue the script with the value.
    protected abstract bool deliver(Continuation task);
    /// Release the memory of a result that nobody reads.
    protected abstract void drop();

    /// The binding returned. Fail if the script would wait for nothing.
    package(meykolau) void opened()
    {
        if (stage >= Stage.queued)
            return;
        synchronized (channel.lock)
            if (answered)
                return;
        require(stage != Stage.refused, Failure.limit, "Too many operations");
        throw new LuauException(Failure.nativeFailure,
                "The operation was neither started nor answered");
    }

    /// Nobody waits anymore. Report whether a worker still owes an answer. The operation then
    /// keeps its places until it arrives.
    package(meykolau) bool abandon(CancelReason reason)
    {
        bool outstanding;

        synchronized (channel.lock)
        {
            this.reason = reason;
            outstanding = stage == Stage.started && !answered;
            withdrawn = !outstanding;
            channel.unlink(this);
            discard();
        }

        if (stage == Stage.queued)
        {
            channel.dismiss(this);
            channel.freed = true;
            gates = null;
        }

        work = null;
        if (!outstanding)
            leave();
        return outstanding;
    }

    private void settle()
    {
        synchronized (channel.lock)
            discard();
    }

    private void discard()
    {
        channel.charged -= charge;
        charge = 0;
        message = code = null;
        drop();
    }

    /// The observer of the binding, once.
    package(meykolau) void delegate(CancelReason) nothrow takeObserver()
    {
        auto taken = observer;
        observer = null;
        return taken;
    }

    package(meykolau) bool wanted()
    {
        return reason == CancelReason.none;
    }

    package(meykolau) void limit(Duration value)
    {
        allowance = value;
    }

    /// Start the time of the wait and return its end, which is `MonoTime.max` without a limit.
    package(meykolau) MonoTime await()
    {
        if (allowance != Duration.max)
            due = MonoTime.currTime + allowance;
        return due;
    }

    package(meykolau) MonoTime deadline() const
    {
        return due;
    }

    /// The answer is in the mailbox, even if the owner has not read it.
    package(meykolau) bool arrived()
    {
        synchronized (channel.lock)
            return answered;
    }

    /// Answer in place of the worker, which never started.
    package(meykolau) void refuse(Failure kind, string text, string code)
    {
        publish(false, 0, kind, text, code, null);
    }

    private void leave()
    {
        if (stage != Stage.started)
            return;
        foreach (Gate gate; gates)
            --gate.used;
        channel.freed |= gates.length != 0;
        gates = null;
    }

    private void launch()
    {
        foreach (Gate gate; gates)
            ++gate.used;
        stage = Stage.started;
        auto begin = work;
        work = null;
        scope (failure)
        {
            leave();
            stage = Stage.opening;
        }
        begin();
    }

    private void requireOpening()
    {
        require(channel.owner is Thread.getThis() && stage == Stage.opening && wanted,
                Failure.runtime, "Only a binding that is running can prepare its operation");
    }

    private bool publish(bool success, size_t size, Failure kind, string text,
            string code, scope void delegate() store)
    {
        bool idle, awaited;

        synchronized (channel.lock)
        {
            if (!channel.attached || answered || withdrawn)
                return false;
            answered = true;

            // An abandoned operation answers only to give its places back.
            awaited = wanted;
            if (awaited)
            {
                if (size <= channel.limit - channel.charged)
                {
                    succeeded = success;
                    this.kind = kind;
                    message = text;
                    this.code = code;
                    charge = size;
                    channel.charged += size;
                    channel.peak = max(channel.peak, channel.charged);
                    if (store)
                        store();
                }
                else
                {
                    this.kind = Failure.limit;
                    message = "Completion payload limit";
                }
            }

            idle = !channel.first;
            channel.append(this);
        }
        if (idle)
            channel.wake.notify();
        return awaited;
    }
}

/// The sink of one external operation. It is the first parameter of a binding that suspends its
/// caller, and `T` is what the script receives.
///
/// The binding runs on the thread of the runtime and prepares the operation. Before `start` nothing
/// exists outside, so the binding can still throw or answer at once. After `start` has run the work,
/// the host owes exactly one `succeed` or `fail`, also for an operation that was cancelled. Until
/// then it occupies its gates and one of `RuntimeOptions.maxPending`, because its worker is busy.
///
/// `succeed`, `fail` and `cancelled` can be called from any thread that Druntime knows.
@AsyncBinding final class Completion(T) : Pending
{
    import std.traits : hasUnsharedAliasing;
    import std.typecons : Rebindable;

    /// Type of a successful result.
    alias Result = T;
    static if (!is(T == void))
    {
        static assert(!hasUnsharedAliasing!T,
                "Completion payload needs immutable or independent storage: " ~ T.stringof);
        private Rebindable!T value;
    }

    package(meykolau) this(Mailbox channel)
    {
        this.channel = channel;
    }

    /// How long the script waits, on the real clock and including the time in a queue. The script then
    /// receives an error with the code `timeout`, although the operation may still take effect.
    /// `Duration.max` waits without a limit, as for an answer from a person, and any other value is
    /// at most `int.max` milliseconds. The default is `RuntimeOptions.operationTimeout`.
    @property void timeout(Duration value)
    {
        requireOpening();
        requireTimeout(value);
        limit = value;
    }

    /// Stop the external work when nobody waits for it anymore. The delegate runs once on the thread
    /// of the runtime, only if the work has started and has not answered. It cannot use the VM.
    void onCancel(void delegate(CancelReason) nothrow stop)
    {
        requireOpening();
        require(stop && !observer, Failure.runtime, "Empty or repeated cancellation observer");
        observer = stop;
    }

    /// Begin the external work as soon as every gate has a place, and take all places together.
    ///
    /// `work` runs on the thread of the runtime, now or in a later step. It launches the worker as
    /// its last action, because an exception from it means that nothing is running. Returns
    /// false if the queue of a gate is full. The binding can then answer in its own words, and
    /// otherwise the script receives an error with the code `limit`.
    bool start(void delegate() work, Gate[] gates...)
    {
        requireOpening();
        require(work !is null, Failure.argument, "Empty operation");
        bool fits = true, room = true;

        foreach (i, Gate gate; gates)
        {
            require(gate && !gates[0 .. i].canFind!"a is b"(gate),
                    Failure.argument, "Empty or repeated gate");
            require(!gate.home || gate.home is channel, Failure.argument,
                    "The gate belongs to another runtime");
            fits &= gate.used + gate.waiting < gate.limit;
            room &= gate.waiting < gate.room;
        }

        foreach (Gate gate; gates)
            gate.home = channel;
        if (!fits && !room)
        {
            stage = Stage.refused;
            return false;
        }

        this.gates = gates.dup;
        this.work = work;
        if (fits)
            launch();
        else
        {
            stage = Stage.queued;
            channel.enroll(this);
        }

        return true;
    }

    static if (is(T == void))
    {
        /// Deliver the end of the operation. False if nobody waits for it.
        bool succeed()
        {
            return publish(true, 0, Failure.init, null, null, null);
        }
    }
    else
    {
        /// Deliver a result without a copy. False if nobody waits for it.
        bool succeed(T result)
        {
            return publish(true, footprint(result), Failure.init, null, null, {
                value = result;
            });
        }
    }

    /// Deliver an error of at most 256 bytes. A script can compare `code`, of at most 64 bytes, with
    /// `error.code`. False if nobody waits for it.
    bool fail(string error, string code = null)
    {
        auto text = clip(error, 256).idup, label = clip(code, 64).idup;
        return publish(false, text.length + label.length,
                Failure.asyncOperation, text, label, null);
    }

    /// Why nobody waits for the result anymore. The worker can stop early, and then calls `fail`.
    @property CancelReason cancelled()
    {
        synchronized (channel.lock)
            return reason;
    }

    protected override void drop()
    {
        static if (!is(T == void))
            value = T.init;
    }

    protected override bool deliver(Continuation task)
    {
        static if (is(T == void))
            return task.resume();
        else
        {
            T result = value;
            return task.resume(result);
        }
    }
}

/// Bytes that a payload keeps alive until its delivery.
private size_t footprint(T)(auto ref const T value)
{
    import std.traits : hasIndirections, isArray, isAssociativeArray;
    import std.typecons : Nullable;

    size_t total = T.sizeof;
    static if (is(immutable T == immutable Nullable!U, U))
        return value.isNull ? total : total + footprint(value.get) - U.sizeof;
    else static if (isAssociativeArray!T)
    {
        foreach (key, ref item; value)
            total += footprint(key) + footprint(item);
        return total;
    }
    else static if (isArray!T)
    {
        alias E = typeof(value[0]);
        static if (!is(T : E[N], size_t N))
            total += value.length * E.sizeof;
        static if (hasIndirections!E)
            foreach (ref item; value)
                total += footprint(item) - E.sizeof;
        return total;
    }
    else static if (is(T == struct))
    {
        foreach (ref field; value.tupleof)
            static if (hasIndirections!(typeof(field)))
                total += footprint(field) - field.sizeof;
        return total;
    }
    else
        return total;
}
