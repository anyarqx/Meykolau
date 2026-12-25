// An application outside the package. It names what the guide names and imports only `meykolau`.
import core.exception : AssertError;
import core.thread : Thread;
import core.time : MonoTime, msecs;
import meykolau;
import std.algorithm : max;
import std.array : replicate;
import std.exception : collectException, enforce;

@ScriptRecord struct Page
{
    int status;
    string text;
}

private Gate service;
private CancelReason stopped;
private Completion!Page waiting;

void fetch(Completion!Page done, string address)
{
    done.timeout = 50.msecs;
    done.onCancel((reason) nothrow{ stopped = reason; });
    done.start({
        if (address == "slow")
            waiting = done;
        else
            done.succeed(Page(200, address));
    }, service);
}

final class ShopError : Exception
{
    this(string message)
    {
        super(message);
    }
}

final class Shop
{
    private int[string] stock;

    @Expose @Query @Description("Counts one product.") int count(string product, int least = 0)
    {
        return max(least, stock.get(product, 0));
    }

    @Expose void add(string product)
    {
        if (product == "")
            throw new ShopError("Name the product");
        ++stock[product];
    }

    @Expose void add(string product, int amount)
    {
        stock[product] += amount;
    }
}

final class Prices
{
    @Expose Value label(Value value)
    {
        return value;
    }
}

/// Its signature names the handles before the library defines them, if one command compiles everything.
Transferred!Value catalog(VM vm)
{
    return transfer(vm.execute!Value("return {}", "catalog"));
}

@ScriptClass(Ownership.scriptOwned) final class Lamp : NominalObject
{
    private VM vm;
    private string type;
    private double brightness = 1, oil = 5;

    this(VM vm, string type)
    {
        this.vm = vm;
        this.type = type;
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
        return type;
    }
}

final class LampMembers
{
    @Expose @property double level(Lamp lamp)
    {
        return lamp.brightness;
    }

    @Expose @property void level(Lamp lamp, double value)
    {
        lamp.brightness = value;
    }

    @Expose @Description("Changes the level over time.") void fade(Completion!void done,
            Lamp lamp, double seconds)
    {
        done.start({ lamp.brightness = 0; done.succeed(); });
    }
}

final class LanternMembers
{
    @Expose @Query double oil(Lamp lantern)
    {
        return lantern.oil;
    }
}

/// Break in a function of the host, or in one that handles an exception of such a function. An Error of
/// each ends the process with a report.
void breakIn(string place)
{
    VMOptions options;
    if (place == "sink")
    {
        options.nativeErrorSink = (failure) {
            throw new AssertError("Broken sink", __FILE__, __LINE__);
        };
    }
    auto vm = new VM(options);
    if (place == "converter")
    {
        vm.registerException(delegate LuauException(ShopError failure) {
            throw new AssertError("Broken converter", __FILE__, __LINE__);
        });
    }
    vm.registerFunction("work", () {
        if (place == "function")
            throw new AssertError("Broken function", __FILE__, __LINE__);
        throw new ShopError("Closed");
    });
    vm.execute("pcall(work)", "defect");
}

/// The deepest that a script can go in the compiler and between Luau and the host.
void nest()
{
    foreach (levels; [900, 100_000])
        foreach (pair; ["()", "{}"])
        {
            immutable open = pair[0 .. 1].replicate(levels), close = pair[1 .. 2].replicate(levels);
            immutable source = "return " ~ open ~ (pair == "()" ? "1" : "") ~ close;
            LuauException refused = collectException!LuauException(compile(source, "nested"));
            enforce(!refused || refused.diagnostic.kind == Failure.compilation, refused.msg);
        }

    auto vm = new VM;
    scope (exit)
        vm.close();
    int deepest;
    vm.registerFunction("enter", (void delegate(int) next, int level) {
        deepest = max(deepest, level);
        next(level + 1);
    });
    LuauException refused = collectException!LuauException(vm.execute(q{
        local function descend(level)
            enter(descend, level)
        end
        descend(1)
    }, "recursion"));
    enforce(refused && deepest > 10, "The recursion did not reach a limit");
}

void main(string[] args)
{
    if (args.length == 2)
    {
        breakIn(args[1]);
        return;
    }

    new Thread(&nest, 1 << 20).start().join();
    auto vm = new VM;
    vm.registerFunction("bytes", () => transfer(vm.newBuffer(8)));
    enforce(vm.execute!int("return buffer.len(bytes())", "consumer") == 8);
    vm.close();
    vm = new VM;
    vm.registerFunction("catalog", () => catalog(vm));
    enforce(vm.execute!string("return type(catalog())", "consumer") == "table");
    vm.close();

    ModuleLimits limits;
    limits.count = 8;
    RuntimeOptions options;
    options.modules = limits;
    auto signal = new WakeSignal;
    options.wake = &signal.notify;
    auto runtime = new Runtime(options);
    scope (exit)
        runtime.close();
    service = new Gate(16, 32);
    runtime.vm.registerFunction!fetch();
    runtime.vm.registerException((ShopError failure) => new LuauException(Failure.argument,
            failure.msg, "shop"));
    runtime.registerModule("@native/shop", new Shop, new Prices);
    runtime.addModule("@project/plan.luau", "return { discount = 2 }");
    runtime.addModule("@project/audit.luau", q{
        return function(limit)
            assert(require("@native/shop").count("none", limit) == limit)
        end
    });
    runtime.vm.register!Lamp();
    auto tag = ManualBinding(Declaration.property("tag", apiType!string), (CallContext call) {
        call.append(call.argument(0).read!Lamp.type);
    });
    runtime.vm.registerShape!Lamp("Lamp", "", null, new LampMembers);
    runtime.vm.registerShape!Lamp("Lantern", "Lamp", [tag], new LanternMembers);
    runtime.vm.setGlobal("lantern", new Lamp(runtime.vm, "Lantern"));
    auto app = runtime.context.child();
    int served;
    app.own(() { ++served; });
    Signal!(string, int) scored = app.newSignal!(string, int)();
    runtime.vm.setGlobal("scored", scored);
    auto task = app.start(q{
        assert(fetch("index").text == "index")
        local ok, failure = pcall(fetch, "slow")
        assert(not ok and typeof(failure) == "HostError" and failure.code == "timeout")
        local shop = require("@native/shop")
        shop.add("tea")
        shop.add("tea", 2)
        assert(shop.count("tea") == 3 and shop.label("one") == "one")
        ok, failure = pcall(shop.add, "")
        assert(not ok and failure.code == "shop" and failure.message == "Name the product")
        lantern.level = 0.5
        assert(lantern.level == 0.5 and lantern:oil() == 5 and lantern.tag == "Lantern")
        lantern:fade(2)
        assert(lantern.level == 0)
    }, "@project/main.luau");
    auto audit = app.startModule("@project/audit",
            runtime.importModule!(int[string])("@project/plan")["discount"]);
    immutable start = MonoTime.currTime;
    double seconds()
    {
        return (MonoTime.currTime - start).total!"usecs" / 1e6;
    }

    while (runtime.step(seconds, StepBudget(64, 100.msecs)).pending)
        signal.wait(runtime.pause(seconds));
    enforce(task.status == TaskStatus.completed, task.diagnostic.message);
    enforce(audit.status == TaskStatus.completed, audit.diagnostic.message);
    immutable ContextUsage usage = app.usage;
    enforce(usage.runs > 2 && usage.longest <= usage.total);
    enforce(stopped == CancelReason.timedOut && !waiting.succeed(Page.init));
    scored.emit("blue", 3);
    app.close();
    enforce(served == 1);
}
