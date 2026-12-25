module tableoverlap;
import meykolau;

@Expose void consume(int[] array)
{
}

@Expose void consume(string[string] map)
{
}

void expose(VM vm)
{
    vm.registerFunction!consume("consume");
}
