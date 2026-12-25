module dynamicdefault;
import meykolau;

int current;
int sample(int value = current)
{
    return value;
}

void expose(VM vm)
{
    vm.registerFunction!sample("sample");
}
