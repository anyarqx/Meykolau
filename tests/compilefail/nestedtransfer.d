module nestedtransfer;
import meykolau;
Returns!(Transferred!Buffer,int) ambiguousResult() { return typeof(return).init; }
void expose(ApiRegistry api) { api.registerFunction!ambiguousResult("ambiguousResult"); }
