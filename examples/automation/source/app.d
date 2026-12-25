import meykolau;
import devices;
import core.thread : Worker = Thread;
import core.time : msecs;
import std.exception : enforce;
import std.json : JSONValue;
import std.stdio : write;

private Completion!int outstanding;
private Worker[] workers;

void readSensor(bool threaded)(Completion!int result, int input)
{
    if (!input)
    {
        result.start({ outstanding = result; });
        return;
    }
    void complete()
    {
        if (input < 0)
            result.fail("Unknown sensor channel");
        else
            result.succeed(input);
    }

    static if (threaded)
    {
        result.start({ workers ~= new Worker(&complete).start(); });
    }
    else
        complete();
}

void simulate(bool threaded)(bool projection)
{
    RuntimeOptions options;
    auto wake = new WakeSignal;
    options.wake = &wake.notify;
    auto runtime = new Runtime(options);
    scope (exit)
    {
        runtime.close();
        foreach (Worker worker; workers)
            worker.join();
    }
    runtime.registerModule!devices("@native/devices");
    runtime.vm.registerFunction!(readSensor!threaded)("readSensor");
    runtime.addModule("@project/controller.luau", import("controller.luau"));
    runtime.addModule("@project/main.luau", import("main.luau"));

    if (projection)
    {
        write(JSONValue(runtime.analysisFiles()).toString);
        return;
    }

    auto ctx = runtime.context.child();
    auto task = ctx.start(import("main.luau"), "@project/main.luau");
    foreach (tick; 0 .. 1000)
    {
        auto report = runtime.step(tick, StepBudget(16, 100.msecs));
        if (!report.pending)
            break;

        static if (threaded)
            if (report.pendingExternal && !report.ready && report.nextWake.isNull)
                enforce(wake.wait(2000.msecs), "Sensor timed out");
    }

    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
    auto idle = ctx.start("readSensor(0)", "@project/idle.luau");
    runtime.step(1000, 1);
    enforce(idle.status == TaskStatus.waiting && outstanding !is null);
    ctx.close();
    enforce(runtime.stats.connections == 0 && runtime.stats.pendingOperations == 0);
    runtime.close();
    enforce(!outstanding.succeed(2));
    outstanding = null;
}

void main(string[] args)
{
    if (args.length == 2 && args[1] == "projection")
        simulate!false(true);
    else
    {
        simulate!false(false);
        simulate!true(false);
    }
}
