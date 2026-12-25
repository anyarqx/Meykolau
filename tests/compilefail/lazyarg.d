module lazyarg;
import meykolau;

int read(lazy int n)
{
    return n;
}

void expose(VM vm)
{
    vm.registerFunction!read("read");
}
