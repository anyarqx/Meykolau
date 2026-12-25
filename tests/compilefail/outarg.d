module outarg;
import meykolau;

void clear(out int n)
{
}

void expose(VM vm)
{
    vm.registerFunction!clear("clear");
}
