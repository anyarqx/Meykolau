module freeoverloads;
import meykolau;

int choose(int n)
{
    return n;
}

string choose(string s)
{
    return s;
}

void expose(VM vm)
{
    vm.registerFunction!choose("choose");
}
