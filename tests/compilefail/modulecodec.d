module modulecodec;
import meykolau;

struct Adapter
{
    alias Wire = int;
    static int encode(Load load)
    {
        return load.size;
    }

    static Load decode(int size)
    {
        return Load(size);
    }
}

@Expose @ScriptCodec!Adapter struct Load
{
    int size;
}

void expose(Runtime runtime)
{
    runtime.registerModule!modulecodec("@native/modulecodec");
}
