module shapereceiver;
import meykolau;

@ScriptClass(Ownership.scriptOwned) final class Part : NominalObject
{
    VM bindingVM()
    {
        return null;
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

final class Members
{
    @Expose double grow(double by)
    {
        return by;
    }
}

void expose(VM vm)
{
    vm.registerShape!Part("Part", "", null, new Members);
}
