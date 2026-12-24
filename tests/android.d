import meykolau;
import std.exception : enforce, assertThrown;

@ScriptClass(Ownership.hostOwned)
class Meter
{
    @Expose int count;
    @Expose int increment()
    {
        return ++count;
    }
}

void main()
{
    VMOptions small;
    small.limits.vmBytes = 1;
    assertThrown!LuauException(new VM(small));
    auto rt = new Runtime;
    scope (exit)
        rt.close();
    import core.time : msecs;

    rt.vm.registerDelegate("bytes", () => transfer(rt.vm.newBuffer(4)));
    rt.vm.register!Meter();
    auto meter = new Meter;
    rt.vm.setGlobal("meter", meter);
    rt.vm.setGlobal("sameMeter", meter);
    auto task = rt.start(q{
        assert(rawequal(meter,sameMeter))
        local b = bytes()
        buffer.writeu32(b,0,meter:increment())
        assert(buffer.readu32(b,0) == 1)
        assert(task.wait(1) == 1)
    }, "@project/smoke.luau");
    rt.step(0, StepBudget(8, 500.msecs));
    enforce(task.status == TaskStatus.waiting, task.diagnostic.message);
    rt.step(1, 8);
    enforce(task.status == TaskStatus.completed && meter.count == 1, task.diagnostic.message);
}
