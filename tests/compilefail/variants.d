module variants;
import meykolau;
import std.sumtype;

@ScriptRecord struct Circle
{
    double radius;
}

@ScriptRecord struct Square
{
    double side;
}

double area(SumType!(Circle, Square) shape)
{
    return 0;
}

void expose(VM vm)
{
    vm.registerFunction!area();
}
