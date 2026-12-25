module ambiguous;
import meykolau;

@ScriptClass(Ownership.hostOwned) class Ambiguous
{
    @Expose int choose(int value)
    {
        return value;
    }

    @Expose double choose(double value)
    {
        return value;
    }
}

void register(VM vm)
{
    vm.register!Ambiguous();
}
