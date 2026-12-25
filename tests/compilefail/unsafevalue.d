module unsafevalue;
import meykolau;

@ScriptValue struct Unsafe
{
    int* slot;
}

void register(VM vm)
{
    vm.register!Unsafe();
}
