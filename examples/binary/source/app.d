import meykolau;
import std.exception : enforce;

int invert(Buffer bytes, int offset, int count)
{
    auto data = bytes.read(offset, count);
    foreach (ref value; data)
        value ^= 255;
    bytes.write(offset, data);
    return count;
}

void main(string[] args)
{
    auto vm = new VM;
    scope (exit)
        vm.close();
    vm.registerDelegate("allocateBytes", (uint size) => transfer(vm.newBuffer(size)));
    vm.registerFunction!invert("invert");
    if (args.length == 2 && args[1] == "definitions")
    {
        import std.stdio : write;

        write(vm.definitions);
        return;
    }
    auto b = vm.execute!Buffer(import("process.luau"), "process.luau");
    scope (exit)
        b.release();
    enforce(vm.execute!bool(`return not pcall(invert, buffer.create(1), "0", 1)`,
            "wrong-type.luau"));
    enforce(b.copyBytes() == [0, 0, 255, 0]);
}
