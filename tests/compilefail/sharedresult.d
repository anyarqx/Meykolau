module sharedresult;
import meykolau;

void load(Completion!(int[]) done)
{
    done.succeed([1]);
}

void expose(VM vm)
{
    vm.registerFunction!load("load");
}
