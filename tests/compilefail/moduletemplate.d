module moduletemplate;
import meykolau;

@Expose T same(T)(T value)
{
    return value;
}

void expose(Runtime runtime)
{
    runtime.registerModule!moduletemplate("@native/moduletemplate");
}
