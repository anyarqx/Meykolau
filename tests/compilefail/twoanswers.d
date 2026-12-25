module twoanswers;
import meykolau;

int load(Completion!int done)
{
    done.succeed(1);
    return 2;
}

void expose(VM vm)
{
    vm.registerFunction!load("load");
}
