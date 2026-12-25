import meykolau;
import std.stdio : writefln;
import persistent : persistent, Meter, sample;
import std.exception : enforce;

int add(int n)
{
    return n + 1;
}

@ScriptRecord struct Measure
{
    double a, b, c, d, e;
}

@ScriptClass(Ownership.scriptOwned) final class Part : NominalObject
{
    private VM vm;
    private double size = 1;

    this(VM vm)
    {
        this.vm = vm;
    }

    VM bindingVM()
    {
        return vm;
    }

    ulong bindingKey() const nothrow @nogc
    {
        return 1;
    }

    string bindingType()
    {
        return "Part";
    }
}

final class PartMembers
{
    @Expose double scaled(Part part, double factor)
    {
        return part.size * factor;
    }

    @Expose @property double size(Part part)
    {
        return part.size;
    }
}

/// The members of a shape, and records and lists in both directions.
private void values()
{
    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.register!Part();
    vm.registerShape!Part("Part", "", null, new PartMembers);
    vm.setGlobal("part", new Part(vm));
    auto numbers = new double[100];
    numbers[] = 1;
    vm.registerFunction("makeRecord", () => Measure(1, 2, 3, 4, 5));
    vm.registerFunction("takeRecord", (Measure measure) => measure.a);
    vm.registerFunction("makeList", () => numbers);
    vm.registerFunction("takeList", (double[] list) => list[0]);

    void loop(string name, int count, string call)
    {
        Function run = vm.execute!Function(
                "local record, list = { a = 1, b = 2, c = 3, d = 4, e = 5 }, table.create(100, 1)
            return function(n) local v = 0 for i = 1, n do v += " ~ call ~ " end return v end",
                name, CompileOptions(true));
        scope (exit)
            run.release();
        sample(name, count, { enforce(run.call!double(count) == count); });
    }

    loop("shape-method", 10_000, "part:scaled(1)");
    loop("shape-property", 10_000, "part.size");
    loop("record-out", 10_000, "makeRecord().a");
    loop("record-in", 10_000, "takeRecord(record)");
    loop("list-out-100", 1000, "makeList()[1]");
    loop("list-in-100", 1000, "takeList(list)");
}

int checksum(Buffer buffer, int offset, int count)
{
    int total;
    foreach (b; buffer.read(offset, count))
        total += b;
    return total;
}

void main()
{
    sample("open-close", 100, {
        foreach (i; 0 .. 100)
        {
            auto vm = new VM;
            vm.close();
        }
    });

    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.registerFunction!add();
    vm.registerFunction!checksum();
    auto manual = Declaration.function_("manualAdd", apiType!int, Parameter("n", apiType!int));
    vm.registerFunction(manual, (CallContext call) {
        enforce(call.length == 1);
        call.append(add(call.argument(0).read!int()));
    });

    auto meter = new Meter;
    vm.register!Meter();
    vm.setGlobal("meter", meter);
    Function driver = vm.execute!Function("return function(n) local v=0 for i=1,n do v=add(v) end return v end",
            "bench", CompileOptions(true));
    scope (exit)
        driver.release();
    sample("binding", 100_000, { enforce(driver.call!int(100_000) == 100_000); });
    Function pureLoop = vm.execute!Function("return function(n) local v=0 for i=1,n do v+=1 end return v end",
            "loop", CompileOptions(true));
    scope (exit)
        pureLoop.release();
    sample("script-loop", 100_000, {
        enforce(pureLoop.call!int(100_000) == 100_000);
    });

    Function throughManual = vm.execute!Function(
            "return function(n) local v=0 for i=1,n do v=manualAdd(v) end return v end",
            "manual", CompileOptions(true));
    scope (exit)
        throughManual.release();
    sample("manual-binding", 100_000, {
        enforce(throughManual.call!int(100_000) == 100_000);
    });

    Function identity = vm.execute!Function("return function(x) return x end",
            "identity", CompileOptions(true));
    scope (exit)
        identity.release();
    sample("protected-call", 10_000, {
        foreach (i; 0 .. 10_000)
            enforce(identity.call!int(i) == i);
    });

    auto table = vm.newTable();
    scope (exit)
        table.release();
    sample("retain-release", 10_000, {
        foreach (i; 0 .. 10_000)
            table.retain().release();
    });

    foreach (int count; [64, 512, 2048])
    {
        import std.conv : to;

        auto handles = new Table[count];
        auto baseline = vm.referenceCount;
        sample("live-handles-" ~ count.to!string, count, {
            foreach (ref handle; handles)
                handle = table.retain();
            foreach (ref Table handle; handles)
                handle.release();
            enforce(vm.referenceCount == baseline);
        });
    }

    auto buf = vm.newBuffer(65536);
    scope (exit)
        buf.release();
    sample("copy-64KiB", 100, {
        foreach (i; 0 .. 100)
            enforce(buf.copyBytes.length == 65536);
    });

    Function sum = vm.execute!Function(q{
        local b = buffer.create(1024)
        buffer.fill(b,0,1)
        return function(width)
            local result = 0
            for _=1,10 do
                for offset=0,1023,width do result += checksum(b,offset,width) end
            end
            return result
        end
    }, "checksum", CompileOptions(true));
    scope (exit)
        sum.release();
    sample("buffer-scalar-1KiB", 10, { enforce(sum.call!int(1) == 10240); });
    sample("buffer-bulk-1KiB", 10, { enforce(sum.call!int(1024) == 10240); });
    Function method = vm.execute!Function(
            "return function(n) for i=1,n do meter:increment() end return meter.value end",
            "methods", CompileOptions(true));
    scope (exit)
        method.release();
    sample("object-method", 10000, {
        auto initial = meter.value;
        enforce(method.call!int(10000) == initial + 10000);
    });

    Function property = vm.execute!Function(
            "return function(n) local v=0 for i=1,n do v+=meter.value end return v end",
            "property", CompileOptions(true));
    scope (exit)
        property.release();
    sample("property-read", 10000, {
        enforce(property.call!int(10000) == meter.value * 10000);
    });

    sample("compile-load-execute", 100, {
        foreach (i; 0 .. 100)
            enforce(vm.execute!int("return 7", "short", CompileOptions(true)) == 7);
    });

    foreach (int length; [64, 512, 2048])
    {
        import std.conv : to;

        auto array = new int[length];
        sample("dense-" ~ length.to!string, 20, {
            foreach (i; 0 .. 20)
                enforce(identity.call!(int[])(array).length == array.length);
        });
    }

    sample("canonical", 1000, {
        foreach (i; 0 .. 1000)
            enforce(identity.call!Meter(meter) is meter);
    });

    sample("register-close", 100, {
        foreach (i; 0 .. 100)
        {
            auto fresh = new VM;
            fresh.register!Meter();
            fresh.close();
        }
    });

    sample("timer-fanout", 128, {
        auto rt = new Runtime;
        scope (exit)
            rt.close();
        auto task = rt.context.start("for i=1,128 do task.spawn(function() task.wait(0) end) end",
            "timers");
        rt.step(0, 256);
        enforce(rt.step(1, 256).pending == 0 && task.status == TaskStatus.completed);
    });

    foreach (int fanout; [16, 128, 512])
    {
        import std.conv : to;

        sample("signal-fanout-" ~ fanout.to!string, fanout, {
            auto rt = new Runtime;
            scope (exit)
                rt.close();
            rt.vm.setGlobal("fanout", fanout);
            auto task = rt.context.start(q{
                local s = require("@std/signal").new()
                local total = 0
                for i=1,fanout do s.event:once(function() total += 1 end) end
                s:emit()
                task.wait()
                assert(total == fanout)
            }, "fanout");
            rt.step(0, 1024);
            enforce(rt.step(1, 1024).pending == 0
                && task.status == TaskStatus.completed, task.diagnostic.message);
        });
    }

    sample("context-handles", 1000, {
        auto rt = new Runtime;
        scope (exit)
            rt.close();
        auto value = rt.vm.newTable();
        scope (exit)
            value.release();
        auto roots = rt.vm.referenceCount;

        foreach (i; 0 .. 1000)
        {
            auto ctx = rt.context.child();
            ctx.references.keep(value);
            ctx.close();
        }

        enforce(rt.vm.referenceCount == roots);
    });
    auto imports = new Runtime;
    scope (exit)
        imports.close();
    foreach (int i; 0 .. 120)
    {
        import std.conv : to;

        imports.addModule("@project/m" ~ i.to!string ~ ".luau", "return 7");
    }
    Function lookup = imports.vm.execute!Function(
            "return function(id) return require(id) end", "@project/bench.luau");
    scope (exit)
        lookup.release();
    int nextModule;
    sample("cold-require", 20, {
        import std.conv : to;

        foreach (i; 0 .. 20)
            enforce(lookup.call!int("./m" ~ (nextModule++).to!string) == 7);
    });
    sample("cached-require", 1000, {
        foreach (i; 0 .. 1000)
            enforce(lookup.call!int("./m0") == 7);
    });

    sample("cold-and-cached-require", 1000, {
        auto rt = new Runtime;
        scope (exit)
            rt.close();
        rt.addModule("@project/library.luau", "return 7");
        auto task = rt.context.start("for i=1,1000 do assert(require('./library') == 7) end",
            "@project/main.luau");
        enforce(rt.step(0, 2).pending == 0 && task.status == TaskStatus.completed,
            task.diagnostic.message);
    });

    values();
    transferredResults();
    persistent();
    auto stats = vm.stats;
    writefln("vm,current=%s,peak=%s,growth-attempts=%s,native-current=%s,native-peak=%s", stats.currentBytes,
            stats.peakBytes, stats.growthAttempts, stats.nativeBytes, stats.peakNativeBytes);
}

private void transferredResults()
{
    auto rt = new Runtime;
    scope (exit)
        rt.close();
    rt.vm.registerFunction("alloc", () => transfer(rt.vm.newBuffer(128)));
    Function make = rt.vm.execute!Function(
            "return function() for i=1,512 do assert(buffer.len(alloc()) == 128) end end",
            "transfer", CompileOptions(true));
    scope (exit)
        make.release();
    auto roots = rt.vm.referenceCount;
    sample("transfer-collect", 512, {
        make.call();
        rt.vm.collect();
        enforce(rt.vm.referenceCount == roots);
    });
}
