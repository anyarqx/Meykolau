module meykolau.async;

import meykolau.vm : Function, number, WakeSignal;
import meykolau.schema : AsyncBinding;
import meykolau.compiler : LuauException, checkText;
import core.sync.mutex : Mutex;
import std.traits : isIntegral;
import std.algorithm : min;

package(meykolau) final class Mailbox
{
    Mutex lock;
    bool attached = true;
    size_t charged, peak, limit;
    size_t[2] usage()
    {
        synchronized (lock)
        {
            return [charged, peak];
        }
    }

    final class Entry
    {
        int task;
        Entry prev, next;
        bool linked;
        this(int task)
        {
            this.task = task;
        }
    }

    Entry first, last;
    WakeSignal wake;
    this(size_t limit, WakeSignal wake = null)
    {
        this.limit = limit;
        this.wake = wake;
        lock = new Mutex;
    }
    // All linkage belongs to the mailbox lock. Each pending operation owns one node.
    void append(Entry e)
    {
        e.prev = last;
        if (last)
            last.next = e;
        else
            first = e;
        last = e;
        e.linked = true;
    }

    void unlink(Entry e)
    {
        if (!e.linked)
            return;
        if (e.prev)
            e.prev.next = e.next;
        else
            first = e.next;
        if (e.next)
            e.next.prev = e.prev;
        else
            last = e.prev;
        e.prev = e.next = null;
        e.linked = false;
    }

    bool ready()
    {
        synchronized (lock)
        {
            return first !is null;
        }
    }

    int pop()
    {
        synchronized (lock)
        {
            if (!first)
                return 0;
            auto e = first;
            unlink(e);
            return e.task;
        }
    }

    void detach()
    {
        synchronized (lock)
        {
            attached = false;
            wake = null;
        }
    }
}

package(meykolau) abstract class Pending
{
    abstract bool resume(Function driver);
    abstract void discard();
}

/// Thread-safe, single-delivery sink. Host code may retain the sink after cancellation.
@AsyncBinding final class Completion(T)
{
    alias Result = T;
    static assert(is(T == bool) || isIntegral!T || is(T == float) || is(T == double) || is(T == string),
            "Completion payload must have independent scalar or immutable text ownership");
    private Mailbox channel;
    private Mailbox.Entry entry;
    private bool closed, published, ok;
    private size_t charge;
    private T value;
    private string message;

    package(meykolau) this(Mailbox channel, int task)
    {
        this.channel = channel;
        entry = channel.new Entry(task);
    }

    bool succeed(T result)
    {
        static if (is(T == string))
            size_t size = result.length;
        else
            size_t size = T.sizeof;
        return publish(result, null, size, true);
    }

    bool fail(string error)
    {
        return publish(T.init, error, min(error.length, 256), false);
    }

    @property bool cancelled()
    {
        synchronized (channel.lock)
        {
            return closed || !channel.attached;
        }
    }

    private bool publish(T result, string error, size_t size, bool success)
    {
        WakeSignal notify;
        synchronized (channel.lock)
        {
            if (!channel.attached || closed || published)
                return false;
            ok = success;
            if (size > channel.limit - channel.charged)
            {
                ok = false;
                message = "Completion payload limit";
            }
            else
            {
                charge = size;
                channel.charged += charge;
                if (channel.peak < channel.charged)
                    channel.peak = channel.charged;
                if (success)
                {
                    static if (is(T == string))
                        value = result.idup;
                    else
                        value = result;
                }
                else
                    message = error[0 .. size].idup;
            }
            published = true;
            if (!channel.first)
                notify = channel.wake;
            channel.append(entry);
        }
        if (notify)
            notify.notify();
        return true;
    }

    private void discard()
    {
        synchronized (channel.lock)
        {
            if (closed)
                return;
            closed = true;
            channel.charged -= charge;
            value = T.init;
            message = null;
            channel.unlink(entry);
        }
    }

    private bool resume(Function driver)
    {
        T copy;
        string error;
        bool success;
        synchronized (channel.lock)
        {
            copy = value;
            error = message;
            success = ok;
        }
        discard();
        try
        {
            if (success)
            {
                static if (is(T == string))
                    checkText(copy);
                else static if (!is(T == bool))
                    number!T(cast(double) copy);
            }
            else
                checkText(error);
        }
        catch (LuauException)
        {
            return driver.call!bool(false, "Invalid completion value");
        }
        if (success)
            return driver.call!bool(true, copy);
        return driver.call!bool(false, error);
    }
}

package(meykolau) final class Delivery(T) : Pending
{
    Completion!T token;
    this(Completion!T token)
    {
        this.token = token;
    }

    override void discard()
    {
        token.discard();
    }

    override bool resume(Function driver)
    {
        return token.resume(driver);
    }
}
