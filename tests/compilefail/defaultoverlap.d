module defaultoverlap;
import meykolau;

@Expose void choose(int n)
{
}

@Expose void choose(int n, string name = "")
{
}

void expose(VM vm)
{
    vm.registerFunction!choose("choose");
}
