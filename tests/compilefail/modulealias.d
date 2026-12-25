module modulealias;
import meykolau;

@Expose @ScriptValue struct Load
{
    int size;
}

@Expose alias Weight = Load;

void expose(Runtime runtime)
{
    runtime.registerModule!modulealias("@native/modulealias");
}
