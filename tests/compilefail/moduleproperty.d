module moduleproperty;
import meykolau;

final class Settings
{
    @Expose @property int volume()
    {
        return 3;
    }
}

void expose(Runtime runtime)
{
    runtime.registerModule("@native/settings", new Settings);
}
