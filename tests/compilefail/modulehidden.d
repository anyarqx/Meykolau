module modulehidden;
import meykolau;

@Expose private int units()
{
    return 2;
}

void expose(Runtime runtime)
{
    runtime.registerModule!modulehidden("@native/modulehidden");
}
