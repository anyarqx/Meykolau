module moduleinstance;
import meykolau;

struct Devices
{
    @Expose int units()
    {
        return 2;
    }
}

void expose(Runtime runtime)
{
    runtime.registerModule!Devices("@native/devices");
}
