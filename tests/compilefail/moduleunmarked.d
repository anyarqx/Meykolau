module moduleunmarked;
import meykolau;

@Expose struct Load
{
    int size;
}

void expose(Runtime runtime)
{
    runtime.registerModule!moduleunmarked("@native/moduleunmarked");
}
