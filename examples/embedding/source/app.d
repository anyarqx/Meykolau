import meykolau;
import std.exception : enforce;
import std.stdio : write;
import std.sumtype : SumType;
import std.conv : to;

@ScriptClass(Ownership.hostOwned)
class Counter
{
    private int current;
    @Expose @Description("Multiplies the value.\nA string becomes its prefix.")
    int scale(int amount)
    {
        return current * amount;
    }

    @Expose string scale(string prefix)
    {
        return prefix ~ current.to!string;
    }

    @Expose @property int value() const
    {
        return current;
    }

    @Expose @property void level(int v)
    {
        current = v;
    }

    @Expose @property int level() const
    {
        return current;
    }

    @Expose @Description("Adds a signed amount to the counter.")
    void increment(int amount = 1)
    {
        current = (cast(long) current + amount).to!int;
    }
}

private bool add(bool hidden)
{
    return hidden;
}

@Expose string add(string left, string right)
{
    return left ~ right;
}

@Expose int add(int left, int right = 1)
{
    return (cast(long) left + right).to!int;
}

@ScriptRecord struct ReadingBatch
{
    string unit;
    int[] readings;
}

@Query @Description("Doubles every reading.") ReadingBatch calibrated(ReadingBatch batch)
{
    foreach (ref value; batch.readings)
        value *= 2;
    return batch;
}

@ScriptRecord @Description("The line met something.") struct Hit
{
    enum kind = "hit";
    @Description("Distance from the origin.") double distance;
}

@ScriptRecord struct Miss
{
    enum kind = "miss";
    string reason;
}

/// Follow a line. The script asks for `kind` before it uses the other fields.
@Query SumType!(Hit, Miss) probe(double distance)
{
    if (distance < 0)
        return typeof(return)(Miss("Behind the origin"));
    return typeof(return)(Hit(distance));
}

void main(string[] args)
{
    VMOptions options;
    options.capabilities = ["device.inspect"];
    auto vm = new VM(options);
    scope (exit)
        vm.close();
    vm.registerFunction!calibrated();
    vm.registerFunction!probe();
    vm.registerFunction!add();
    vm.register!Counter();
    vm.register!Reading();
    vm.registerOperator!(Reading, plus)("__add");
    vm.register!Mode();
    vm.exportType!Mode();
    vm.registerFunction!inverse();
    vm.registerFunction!reading();
    vm.registerFunction!checked();
    vm.register!Sensor();
    vm.register!Device();
    vm.exportType!Device();
    vm.registerFunction!asDevice();
    vm.registerFunction!sensor();
    auto factory = Declaration.function_("createDevice", apiType!Device);
    factory.capability = "device.inspect";

    foreach (name; ["Sensor", "Device"])
        factory.overloads ~= Declaration.function_(factory.name,
                ApiType.named(name), Parameter("kind", ApiType.literal(name)));

    vm.registerFunction(factory, (CallContext call) {
        switch (call.argument(0).read!string())
        {
        case "Device":
            call.append(new Device(1));
            break;
        case "Sensor":
            call.append(new Sensor(3));
            break;
        default:
            throw new LuauException(Failure.argument, "Unknown device kind");
        }
    });

    auto counter = new Counter;
    vm.setGlobal("calibration", [[1, 2]]);
    vm.setGlobal("counter", counter);
    vm.setGlobal("sameCounter", counter);

    if (args.length == 2 && args[1] == "editor-docs")
    {
        write(vm.api.editorDocumentation);
        return;
    }

    if (args.length == 2 && args[1] == "definitions")
    {
        write(vm.api.definitions);
        return;
    }

    if (args.length == 2 && args[1] == "json")
    {
        write(vm.api.json);
        return;
    }

    if (args.length == 2 && args[1] == "markdown")
    {
        write(vm.api.markdown);
        return;
    }

    vm.execute(import("consumer.luau"), "consumer.luau");
    auto result = vm.execute!int(q{
        assert(add("a","b") == "ab" and not pcall(add, false))
        assert(checked(4) == 4 and not pcall(checked, 0))
        local r = reading(8)
        assert((r + reading(2)).amount == 10)
        assert(inverse(Mode.active) == "standby" and not pcall(inverse, "unknown"))
        assert(r.amount == 8 and not pcall(function() r.amount = 9 end))
        counter.level = 0
        assert(createDevice("Sensor"):sample() == 3)
        assert(not pcall(createDevice, "Other"))
        assert(Device.new("9").serial == 9)
        assert(Device.versionOf(2) == 3 and Device.versionOf("v") == "v")
        assert(not pcall(Device.versionOf,{}))
        local device = Device.new(3)
        assert(device.serial == 3 and device:inspect() == 3)
        local derived = sensor()
        assert(rawequal(derived, asDevice(derived)))
        assert(asDevice(derived):inspect() == 8)
        assert(rawequal(counter, sameCounter))
        local byObject = {[counter] = 1}
        assert(byObject[sameCounter] == 1)
        counter:increment()
        local increment = counter.increment
        increment(counter, 40)
        assert(not pcall(increment, {}, 2))
        assert(not pcall(increment, r, 2))
        assert(not pcall(increment, buffer.create(8), 2))
        assert(not pcall(function() return counter.current end))
        assert(not pcall(function() return device.unregistered end))
        local make = Device.new
        assert(not pcall(make, false))
        assert(not pcall(function() counter.value = 9 end))
        assert(counter:scale(2) == 82 and counter:scale("n") == "n41")
        return add(counter.value)
    }, "embedding.luau");
    enforce(result == 42);
    Function pair = vm.execute!Function(
            "return function(x) return x.value, nil, x end", "pair.luau");
    scope (exit)
        pair.release();
    import std.typecons : Nullable;

    auto values = pair.call!(Returns!(int, Nullable!string, Counter))(counter);
    enforce(values[0] == 41 && values[1].isNull && values[2] is counter);
    vm.invalidate(counter);
    enforce(vm.execute!bool("return not pcall(function() counter:increment() end)", "invalidated"));
}

@ScriptClass(Ownership.scriptOwned)
class Device
{
    @Constructor this(int serial)
    {
        this.serial = serial;
    }

    @Constructor this(string serial)
    {
        this.serial = serial.to!int;
    }

    @Expose static int versionOf(int n)
    {
        return n + 1;
    }

    @Expose static string versionOf(string text)
    {
        return text;
    }

    @Expose @ReadOnly int serial;
    @Expose @Capability("device.inspect") int inspect()
    {
        return serial;
    }
}

@ScriptClass(Ownership.scriptOwned)
class Sensor : Device
{
    this(int serial)
    {
        super(serial);
    }

    @Expose int sample()
    {
        return serial;
    }

    override int inspect()
    {
        return super.inspect() + 1;
    }
}

Device asDevice(Device value)
{
    return value;
}

Sensor sensor()
{
    return new Sensor(7);
}

@ScriptValue struct Reading
{
    @Expose int amount;
}

Reading reading(int amount)
{
    return Reading(amount);
}

struct PositiveCodec
{
    alias Wire = int;
    static int encode(Positive v)
    {
        enforce(v.n > 0);
        return v.n;
    }

    static Positive decode(int n)
    {
        enforce(n > 0);
        return Positive(n);
    }
}

@ScriptCodec!PositiveCodec struct Positive
{
    int n;
}

Positive checked(Positive v)
{
    return v;
}

enum Mode
{
    standby,
    active
}

Mode inverse(Mode mode)
{
    return mode == Mode.active ? Mode.standby : Mode.active;
}

Reading plus(Reading a, Reading b)
{
    return Reading(add(a.amount, b.amount));
}
