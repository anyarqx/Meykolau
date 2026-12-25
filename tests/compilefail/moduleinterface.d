module moduleinterface;
import meykolau;

@Expose interface Load
{
    int size();
}

void expose(Runtime runtime)
{
    runtime.registerModule!moduleinterface("@native/moduleinterface");
}
