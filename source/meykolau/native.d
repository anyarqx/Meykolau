module meykolau.native;

package(meykolau):
struct State;
alias Entry = extern (C) int function(void*, State*, int, char*, size_t) nothrow;

/// Value tags of the pinned Luau revision.
enum Tag : int
{
    nil = 0,
    boolean = 1,
    number = 3,
    vector = 4,
    string = 5,
    table = 6,
    function_ = 7,
    userdata = 8,
    thread = 9,
    buffer = 10
}

enum OpCode : int
{
    seal,
    load,
    pushString,
    retain,
    setGlobal,
    getGlobal,
    newTable,
    rawGet,
    rawSet,
    newBuffer,
    closure,
    hostObject,
    collect,
    scriptObject,
    freeze,
    copyValue,
    threadError,
    weakKeys,
    tableMeta,
    boundedCount,
    managedThread,
    field,
    typeMeta,
    clone,
    record,
    list,
    fill,
    fillPairs
}

/// One field of a record. Without a constant text its value is on the stack.
struct RecordField
{
    const(char)* name;
    const(char)* constant;
    size_t size;
}

/// States of a cancellation token.
enum TokenState : uint
{
    live,
    requested,
    retired
}

/// Failures reported by `mx_op` and `mx_call`.
enum Status : int
{
    timeout = -2,
    cancelled = -1,
    outOfMemory = 4
}

/// The result of an `Entry` that leaves its coroutine waiting.
enum int suspended = int.min;

/// Results of `mx_compile`.
enum CompileStatus : int
{
    compiled,
    /// The output is a diagnostic.
    rejected,
    outOfMemory,
    /// The compiler broke its contract.
    failed
}

struct Operation
{
    const(char)* data;
    size_t size;
    const(char)* name;
    void* context;
    Entry entry;
    /// Object or callback identity, or the time limit of a load in nanoseconds. Registry
    /// references and type slots use `slot`.
    long id;
    OpCode code;
    int slot;
}

/// Storage of a token that any thread can change. Only the bridge reads and writes it.
struct Token
{
    private uint state;
}

extern (C) nothrow @nogc
{
    void mx_token_init(Token*);
    int mx_token_settle(Token*, TokenState);
    int mx_token_requested(const(Token)*);
    void mx_cancellation(State*, const(Token)*, const(Token)*);
    State* mx_open(size_t, size_t);
    void mx_close(State*);
    int mx_op(State*, Operation*, int);
    State* mx_reserve(State*);
    int mx_shelter(State*, int);
    bool* mx_refused(State*);
    int mx_retire(State*, int, int, int, int, const(char)*);
    int mx_call(State*, int, long, char*, size_t, char*, size_t);
    const(char)* mx_failure(State*, int*, const(char)**);
    void mx_failure_site(State*, const(char)*, size_t, const(char)*, size_t,
            const(char)*, size_t);
    const(char)* mx_caller(State*);
    int mx_release(State*, long*, size_t*);
    int mx_copyvalue(State*, int, int, void*, size_t);
    long mx_object(State*, int);
    const(char)* mx_errortext(State*, int);
    int mx_copytype(State*, int);
    void mx_getref(State*, int);
    CompileStatus mx_compile(const(char)*, size_t, int, char**, size_t*);
    void mx_free(void*);
    size_t mx_number(double, char*, size_t);
    const(char)* mx_revision();
    size_t mx_layout(uint);
    size_t mx_current(State*);
    size_t mx_peak(State*);
    size_t mx_attempts(State*);
    void mx_fail(State*, size_t);
    int lua_gettop(State*);
    void lua_settop(State*, int);
    int lua_checkstack(State*, int);
    int lua_isyieldable(State*);
    int lua_objlen(State*, int);
    int lua_rawiter(State*, int, int);
    Tag lua_type(State*, int);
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

/// The spelling of `tostring` in Luau: the fewest digits that read back as the same number.
/// Phobos parses with the precision of `real`, which does not exceed `double` on Windows.
string numberText(double value) nothrow
{
    char[48] text = void;
    return text[0 .. mx_number(value, text.ptr, text.length)].idup;
}

private size_t[] sharedLayout() @safe pure nothrow
{
    import std.traits : EnumMembers;

    size_t[] values = [Operation.sizeof, Operation.alignof];
    static foreach (field; Operation.tupleof)
        values ~= field.offsetof;
    values ~= [double.sizeof, (void*).sizeof, 3, float.sizeof];
    static foreach (tag; EnumMembers!Tag)
        values ~= tag;
    values ~= [
        Status.outOfMemory, 1, Status.timeout, Status.cancelled,
        CompileStatus.rejected, CompileStatus.outOfMemory, CompileStatus.failed,
        Token.sizeof, Token.alignof, TokenState.requested
    ];
    static foreach (code; EnumMembers!OpCode)
        values ~= code;
    values ~= [
        RecordField.sizeof, RecordField.constant.offsetof,
        RecordField.size.offsetof, suspended
    ];
    return values;
}

/// Compare the records and the constants that D assumes with the linked bridge.
bool compatible() nothrow @nogc
{
    import core.stdc.string : strlen;

    static immutable expected = sharedLayout();
    foreach (i, value; expected)
        if (mx_layout(cast(uint) i) != value)
            return false;
    return mx_layout(cast(uint) expected.length) == size_t.max && strlen(mx_revision()) == 64;
}
