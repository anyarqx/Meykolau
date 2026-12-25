module modulerecord;
import meykolau;

@Expose @ScriptRecord struct Load
{
    int size;
}

void expose(Runtime runtime)
{
    runtime.registerModule!modulerecord("@native/modulerecord");
}
