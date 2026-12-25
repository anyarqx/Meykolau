module uncoded;
import meykolau;

struct Record
{
    int n;
}

void consume(Record value)
{
}

void expose(VM vm)
{
    vm.registerFunction!consume("consume");
}
