module collision;
import meykolau;

@ScriptClass(Ownership.hostOwned) class Aliased
{
    @Expose int size;
    @Expose @ScriptName("size") int count;
}

void expose(VM vm)
{
    vm.register!Aliased();
}
