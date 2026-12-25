module persistent;

import meykolau;
import std.stdio : writefln;
import core.time : MonoTime;
import core.memory : GC;
import std.exception : enforce;

@ScriptClass(Ownership.hostOwned) final class Meter
{
    @Expose int value;
    @Expose int increment()
    {
        return ++value;
    }
}

void sample(string name, int count, scope void delegate() work,
        scope void delegate(int) observed = null)
{
    foreach (i; 0 .. 6)
    {
        auto allocated = GC.stats.allocatedInCurrentThread;
        auto gc = GC.profileStats;
        auto start = MonoTime.currTime;
        work();
        auto ns = (MonoTime.currTime - start).total!"nsecs";
        auto after = GC.profileStats;
        auto bytes = GC.stats.allocatedInCurrentThread - allocated;
        if (observed)
            observed(i);
        if (i)
            writefln("%s,%s,%s,%s,%s,%s", name, count, ns, bytes, after.numCollections - gc.numCollections,
                    (after.totalPauseTime - gc.totalPauseTime).total!"nsecs");
    }
}

private void reply(Completion!int sink)
{
    enforce(sink.succeed(1));
}

void persistent()
{
    import std.conv : to;

    RuntimeOptions options;
    options.maxPending = 512;
    auto rt = new Runtime(options);
    scope (exit)
        rt.close();
    rt.vm.register!Meter();
    rt.vm.registerFunction!reply();
    auto roots = rt.vm.referenceCount;
    sample("idle-step", 1000, {
        foreach (i; 0 .. 1000)
            enforce(rt.step(0, 32).pending == 0);
    });

    foreach (int fanout; [0, 8, 64])
    {
        Signal!int source = rt.context.newSignal!int();
        scope (exit)
            source.close();
        int delivered;
        Connection[] listeners;
        foreach (i; 0 .. fanout)
            listeners ~= source.connect((int x) { delivered += x; });
        scope (exit)
            foreach (Connection listener; listeners)
                listener.disconnect();
        sample("persistent-emit-" ~ fanout.to!string, 32, {
            int before = delivered;

            foreach (i; 0 .. 32)
            {
                source.emit(1);
                rt.step(0, 128);
            }

            enforce(delivered - before == 32 * fanout);
        });
    }
    Signal!int stream = rt.context.newSignal!int();
    sample("connection-churn", 256, {
        foreach (i; 0 .. 256)
            stream.connect((int x) {}).disconnect();
        rt.vm.collect();
        enforce(!rt.stats.connections);
    });

    stream.close();
    foreach (int count; [16, 128, 512])
    {
        auto work = q{
            local tasks = {}
            for i=1,N do tasks[i] = task.delay(100,function() error("dead timer") end) end
            for i=1,N do task.cancel(tasks[i]) end
            for i=1,N do task.spawn(function() assert(reply() == 1) end) end
        };
        import std.array : replace;

        work = work.replace("N", count.to!string);
        sample("cancel-complete-" ~ count.to!string, count, {
            auto job = rt.context.start(work, "churn");
            rt.step(0, 1024);
            enforce(rt.step(0, 1024).pending == 0 && job.status == TaskStatus.completed);
            enforce(!rt.stats.timers && !rt.stats.queuedBytes && !rt.stats.pendingOperations);
        });
    }

    sample("yielding-emit", 64, {
        auto job = rt.context.start(q{
            local s = require("@std/signal").new()
            local n = 0
            for i=1,8 do s.event:connect(function() task.wait(0); n+=1 end) end
            for i=1,8 do s:emit() end
            task.wait(0); task.wait(0)
            assert(n == 64); s:close()
        }, "yielding");
        foreach (i; 0 .. 3)
            rt.step(0, 128);
        enforce(job.status == TaskStatus.completed, job.diagnostic.message);
    });

    sample("context-objects", 256, {
        auto objects = rt.vm.objectScope();
        auto ctx = rt.context.child();
        auto published = rt.vm.newTable();
        scope (exit)
            published.release();

        foreach (i; 0 .. 256)
        {
            published.set(i + 1, objects.adopt(new Meter));
            ctx.references.keep(published);
        }

        enforce(rt.vm.stats.objects == 256);
        objects.close();
        ctx.close();
        enforce(rt.vm.stats.objects == 0);
    });

    void memory(int iteration)
    {
        version (linux)
        {
            import std.file : readText;
            import std.string : lineSplitter, startsWith;

            foreach (string line; readText("/proc/self/status").lineSplitter)
                if (line.startsWith("VmRSS:") || line.startsWith("VmHWM:"))
                    writefln("process-memory,%d,%s", iteration, line);
        }
    }

    sample("four-live-vms", 4, {
        Runtime[4] live;
        foreach (ref runtime; live)
            runtime = new Runtime;
        foreach (Runtime runtime; live)
        {
            auto ctx = runtime.context.child();
            auto task = ctx.start("task.wait(5)", "worker");
            runtime.step(0, 1);
            ctx.close();
            enforce(task.status == TaskStatus.cancelled && !runtime.stats.tasks);
            runtime.close();
        }
    }, &memory);
    rt.vm.collect();
    enforce(rt.vm.referenceCount == roots);
}
