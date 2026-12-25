module pointer;
import meykolau;

int nativePointer(int* address)
{
    return *address;
}

void register(VM vm)
{
    vm.registerFunction!nativePointer("pointer");
}
