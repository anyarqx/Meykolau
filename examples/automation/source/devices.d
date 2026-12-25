module devices;
import meykolau;

@Expose @Description("Units produced during one sensor sample.")
int units()
{
    return 2;
}

@Expose @ScriptClass(Ownership.scriptOwned) final class Storage
{
    @Constructor this(int capacity)
    {
        this.capacity = capacity;
    }

    @Expose @ReadOnly int capacity;
}

@Expose @Description("Describes what a device produced.") int output(int units)
{
    return units;
}

@Expose string output(string label)
{
    return label;
}
