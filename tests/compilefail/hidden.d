module hidden;
import meykolau;

@ScriptClass(Ownership.hostOwned) class Hidden
{
    @Expose private int secret;
}

void register(VM vm)
{
    vm.register!Hidden();
}
