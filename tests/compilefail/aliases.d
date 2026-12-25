module aliases;
import meykolau;

enum Status
{
    stopped = 0,
    ended = 0
}

void register(VM vm)
{
    vm.register!Status();
}
