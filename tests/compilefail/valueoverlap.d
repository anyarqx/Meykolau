module valueoverlap;
import meykolau;

@ScriptClass(Ownership.hostOwned) class Box
{
    @Expose int put(Value value)
    {
        return 0;
    }

    @Expose int put(int value)
    {
        return value;
    }
}

void register(VM vm)
{
    vm.register!Box();
}
