module nestedtransfer;
import meykolau;

Returns!(Transferred!Buffer, int) ambiguousResult()
{
    return typeof(return).init;
}

void expose(VM vm)
{
    vm.registerFunction!ambiguousResult("ambiguousResult");
}
