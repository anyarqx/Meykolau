module reference;
import meykolau;

void modify(ref int value)
{
    value++;
}

void register(VM vm)
{
    vm.registerFunction!modify("modify");
}
