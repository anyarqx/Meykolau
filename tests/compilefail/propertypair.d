module propertypair;
import meykolau;

@ScriptClass(Ownership.hostOwned) class Device
{
    @Expose @property int level()
    {
        return 1;
    }

    @Expose @property void level(string v)
    {
    }
}

void register(VM vm)
{
    vm.register!Device();
}
