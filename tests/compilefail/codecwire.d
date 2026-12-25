module codecwire;
import meykolau;

struct Adapter
{
    alias Wire = Buffer[];
    static Wire encode(Custom value)
    {
        return value.bytes;
    }

    static Custom decode(Wire wire)
    {
        return Custom(wire);
    }
}

@ScriptCodec!Adapter struct Custom
{
    Buffer[] bytes;
}

Custom echo(Custom value)
{
    return value;
}

void expose(VM vm)
{
    vm.registerFunction!echo("echo");
}
