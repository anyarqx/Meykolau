module meykolau.native;

package(meykolau):
struct State;
alias CancelCheck = extern (C) int function(void*) nothrow @nogc;
alias Entry = extern (C) int function(void*, State*, char*, size_t) nothrow;
enum OpCode : int
{
    seal = 0,
    load = 1,
    pushString = 2,
    retain = 3,
    setGlobal = 5,
    getGlobal = 6,
    newTable = 7,
    rawGet = 8,
    rawSet = 9,
    newBuffer = 10,
    closure = 11,
    hostObject = 12,
    next = 13,
    collect = 14,
    scriptObject = 15,
    freeze = 16,
    copyValue = 17,
    threadError = 18,
    weakKeys = 19,
    tableMeta = 20,
    boundedCount = 21,
    retireThread = 22,
}

struct Operation
{
    const(char)* data;
    size_t size;
    const(char)* name;
    void* context;
    Entry entry;
    OpCode code;
    int slot;
    int category;
    char[256] error;
}

extern (C) nothrow @nogc
{
    void mx_cancellation(State*, CancelCheck, void*, void*);
    State* mx_open(size_t, size_t);
    void mx_close(State*);
    int mx_op(State*, Operation*, int);
    int mx_call(State*, Operation*, int, long, char*, size_t, char*, size_t);
    void mx_failure_site(State*, const(char)*, size_t, const(char)*, size_t);
    const(char)* mx_caller(State*);
    int mx_release(State*, int*, size_t*);
    int mx_copyvalue(State*, int, int, void*, size_t);
    int mx_object(State*, int);
    void mx_getref(State*, int);
    int mx_compile(const(char)*, size_t, int, char**, size_t*);
    void mx_free(void*);
    const(char)* mx_revision();
    size_t mx_layout(uint);
    size_t mx_current(State*);
    size_t mx_peak(State*);
    size_t mx_attempts(State*);
    void mx_fail(State*, size_t);
    int lua_gettop(State*);
    void lua_settop(State*, int);
    int lua_checkstack(State*, int);
    int lua_objlen(State*, int);
    void lua_insert(State*, int);
    int lua_type(State*, int);
    const(void)* lua_topointer(State*, int);
    int lua_toboolean(State*, int);
    double lua_tonumberx(State*, int, int*);
    const(char)* lua_tolstring(State*, int, size_t*);
    const(float)* lua_tovector(State*, int);
    void* lua_tobuffer(State*, int, size_t*);
    void lua_pushnil(State*);
    void lua_pushvalue(State*, int);
    void lua_pushboolean(State*, int);
    void lua_pushnumber(State*, double);
    void lua_pushvector(State*, float, float, float);
    int lua_unref(State*, int);
}

bool compatible()
{
    import std.string : fromStringz;

    if (fromStringz(mx_revision()).length != 64)
        return false;
    immutable size_t[] layout = [
        Operation.sizeof, Operation.alignof, Operation.data.offsetof,
        Operation.size.offsetof, Operation.name.offsetof,
        Operation.context.offsetof, Operation.entry.offsetof,
        Operation.code.offsetof, Operation.slot.offsetof,
        Operation.category.offsetof, Operation.error.offsetof, double.sizeof,
        (void*).sizeof, 3, float.sizeof, 0, 1, 3, 4, 5, 6, 7, 8, 9, 10, 4, 1
    ];
    foreach (i, expected; layout)
        if (mx_layout(cast(uint) i) != expected)
            return false;
    import std.traits : EnumMembers;

    static foreach (i, op; EnumMembers!OpCode)
        if (mx_layout(cast(uint)(layout.length + i)) != cast(size_t) op)
            return false;
    return true;
}
