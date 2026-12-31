#include "lua.h"
#include "lualib.h"
#include "Luau/Common.h"
#include "Luau/Compiler.h"
#include "lnumutils.h"
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstdio>
#include <cstring>
#include <new>
#include <limits>
#include <string>
#include <string_view>
#include <utility>
#if defined(_WIN32)
#define NOMINMAX
#include <windows.h>
#include <bcrypt.h>
#else
#include <sys/random.h>
#include <unistd.h>
#endif

// Finished work that upstream still ships turned off. The linker reports a removed flag.
// - ConstantRecordFix: release compilation gives the wrong value to a conditional
//   expression with a table branch inside an unrolled loop.
// - NoOverflows: scripts reach signed overflow and oversized shifts through bit32 and
//   buffer arguments. bit32.extract then returns a value instead of raising an error.
// - GcHeapShrinkFix: the collector computes its next start from the growth of the heap. After a
//   full collection the heap has shrunk, and the calculation overflows.
// - ExportValueSyntax, IfLocalSyntax, WhileLocalSyntax: `export` for values, `if local` and
//   `while local`, which the pinned editor accepts.
LUAU_FASTFLAG(LuauCompileConstantRecordFix)
LUAU_FASTFLAG(LuauCompileNoOverflows)
LUAU_FASTFLAG(LuauNoOverflows)
LUAU_DYNAMIC_FASTFLAG(LuauGcHeapShrinkFix)
LUAU_FASTFLAG(LuauExportValueSyntax)
LUAU_FASTFLAG(LuauExperimentalIfLocalSyntax)
LUAU_FASTFLAG(LuauExperimentalWhileLocalSyntax)

// Upstream registers flags during static initialization, so select them on first use.
static void configure() {
    static const bool configured = [] {
        FFlag::LuauCompileConstantRecordFix.value = true;
        FFlag::LuauCompileNoOverflows.value = true;
        FFlag::LuauNoOverflows.value = true;
        DFFlag::LuauGcHeapShrinkFix.value = true;
        FFlag::LuauExportValueSyntax.value = true;
        FFlag::LuauExperimentalIfLocalSyntax.value = true;
        FFlag::LuauExperimentalWhileLocalSyntax.value = true;
        return true;
    }();
    (void)configured;
}

// A flag that any thread can set, in storage that D owns. Every access goes through the
// functions below, so the atomic contract is the one of C++ alone. The values are
// TokenState in native.d.
using Token = std::atomic<std::uint32_t>;
static_assert(sizeof(Token) == sizeof(std::uint32_t) && Token::is_always_lock_free);
constexpr std::uint32_t tokenLive = 0, tokenRequested = 1;
static const Token neverRequested{tokenLive};

extern "C" void mx_token_init(Token* token) { new (token) Token{tokenLive}; }

/// Leave the live state for `next` once. A true result orders the caller's earlier writes
/// before whatever the reader of the new state does.
extern "C" int mx_token_settle(Token* token, std::uint32_t next) {
    std::uint32_t expected = tokenLive;
    return token->compare_exchange_strong(expected, next, std::memory_order_acq_rel);
}

extern "C" int mx_token_requested(const Token* token) {
    return token->load(std::memory_order_acquire) == tokenRequested;
}

// These records contain no objects requiring unwinding. A pointer to an
// operation lives only for the duration of its synchronous protected call.
using Entry = int (*)(void*, lua_State*, int, char*, size_t);
// Declared in the same order in native.d. mx_layout compares both.
enum class OpCode : int {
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
    fillPairs,
};

/// One field of a record that D returns. Without a constant text the value is on the stack. Declared in
/// native.d too.
struct RecordField {
    const char* name;
    const char* constant;
    size_t size;
};

struct Operation {
    const char* data;
    size_t size;
    const char* name;
    void* context;
    Entry entry;
    std::int64_t id; // the time limit in nanoseconds when loading
    OpCode code;
    int slot;
};

/// Userdata that this bridge creates. Everything else that a script holds has tag zero.
enum UserdataTag : int { wrapperTag = 1, copyTag, callbackTag, errorTag };

/// Results of mx_op and mx_call beside the status codes of Luau. Declared as Status in native.d.
constexpr int statusTimeout = -2, statusCancelled = -1;

/// A failure that no D callback classified.
constexpr int uncategorized = -1;

/// The result of a callback that leaves its coroutine waiting. Declared as `suspended` in native.d.
constexpr int suspendedResult = std::numeric_limits<int>::min();

struct Release {
    std::int64_t id;
    size_t serial;
    Release* next;
};

struct Wrapper {
    std::int64_t id;
    Release* release;
};

// The latest failed operation or call. The owner reads it before entering the VM again.
struct Failure {
    int category;
    char message[256];
    char code[65]; // empty if no D callback raised it
};

struct FailureSite {
    char code[sizeof(Failure::code)];
    char source[201];
    char trace[1024];
};

struct Heap {
    size_t limit, current, peak, largest, attempts, failAt;
    int dispatch, wrappers, handler, errorMeta;
    char* trace;
    size_t traceSize;
    unsigned callDepth;
    std::chrono::steady_clock::time_point deadline;
    int unread; // see checksUntilReading
    bool expired;
    bool hosting;   // a D callback is running, and it finishes what it started
    bool shrinking; // see Shrinking
    bool exhausted; // see protectedCall
    bool refused;   // see mx_refused
    bool ending;    // see mx_shelter
    size_t serial;
    Release* released;
    const Token* principal;
    const Token* task;
    lua_State* reserve; // see mx_reserve
    int retirement, reset;
    Failure failure;
    FailureSite pendingSite;
};

/// How many checks may pass until the next reading of the clock. Scripts check at every call and every
/// turn of a loop, far more often than time matters. A check can also follow a slow library call, so
/// fewer of them pass when less time is left.
static int checksUntilReading(std::int64_t nanosecondsLeft) {
    constexpr int most = 15;
    return int(std::clamp<std::int64_t>(nanosecondsLeft >> 20, 0, most)); // about one for a millisecond
}

/// A callback of the host can take longer than a turn of a loop.
constexpr int callbackChecks = 4;
/// An allocation of this size takes time itself.
constexpr size_t slowAllocation = 1 << 20;

static bool stopping(Heap* h);
static bool cancelled(Heap* h);

static void* allocate(void* user, void* block, size_t old, size_t size) {
    auto* h = static_cast<Heap*>(user);
    if (old > h->current) std::abort();
    if (!size) {
        std::free(block);
        h->current -= old;
        return nullptr;
    }

    // Luau's allocator contract requires equal-size and shrinking requests
    // to succeed. If libc cannot shrink physically, retain the larger block
    // while accounting for the VM's new logical size.
    if (size <= old) {
        void* smaller = size == old ? block : std::realloc(block, size);
        h->current -= old - size;
        return smaller ? smaller : block;
    }

    const size_t others = h->current - old;
    if (++h->attempts == h->failAt) return nullptr;
    if (!h->shrinking && (others > h->limit || size > h->limit - others)) {
        h->refused = true;
        return nullptr;
    }
    // One library call or one load can work for long between two interrupts. Refusing
    // the next page ends it. The caller then reports the deadline, not the memory.
    if (size >= slowAllocation) h->unread = 0;
    if (h->callDepth && !h->hosting && stopping(h)) return nullptr;
    void* result = std::realloc(block, size);

    if (result) {
        h->current = h->current - old + size;
        h->peak = std::max(h->peak, h->current);
        h->largest = std::max(h->largest, size);
    }

    return result;
}

/// Lets a request pass the heap limit while an object gives back more than it takes. It surrounds the
/// protected call, because an error of Luau leaves that call without running destructors inside it.
class Shrinking {
public:
    explicit Shrinking(Heap* h) : h(h) { h->shrinking = true; }
    ~Shrinking() { h->shrinking = false; }
    Shrinking(const Shrinking&) = delete;

private:
    Heap* h;
};

static Heap* heap(lua_State* L) {
    void* h;
    lua_getallocf(L, &h);
    return static_cast<Heap*>(h);
}

/// The collector cannot run D code. It queues the identity for the next check of the owner.
static void enqueue(lua_State* L, Release* node) {
    if (!node) return;
    Heap* h = heap(L);
    node->next = h->released;
    h->released = node;
}

static void collectedWrapper(lua_State* L, void* payload) {
    enqueue(L, static_cast<Wrapper*>(payload)->release);
}

static bool popRelease(Heap* h, std::int64_t* id, size_t* serial) {
    auto* node = h->released;
    if (!node) return false;
    *id = node->id;
    *serial = node->serial;
    h->released = node->next;
    allocate(h, node, sizeof(Release), 0);
    return true;
}

extern "C" int mx_release(lua_State* L, std::int64_t* id, size_t* serial) {
    return popRelease(heap(L), id, serial);
}

struct CallbackData {
    Entry entry;
    void* context;
    Release* release;
};

static void collectedCallback(lua_State* L, void* payload) {
    enqueue(L, static_cast<CallbackData*>(payload)->release);
}

struct HostError {
    FailureSite site;
    Failure failure;
};

static HostError* hostError(lua_State* L, int index) {
    return static_cast<HostError*>(lua_touserdatatagged(L, index, errorTag));
}

static int errorString(lua_State* L) {
    auto* error = hostError(L, 1);
    if (!error) luaL_error(L, "Expected host error");
    lua_pushstring(L, error->failure.message);
    return 1;
}

/// What a script can read from an error of the host.
static int errorMember(lua_State* L) {
    auto* error = hostError(L, 1);
    const std::string_view name = luaL_checkstring(L, 2);
    if (error && name == "message") lua_pushstring(L, error->failure.message);
    else if (error && name == "code") lua_pushstring(L, error->failure.code);
    else luaL_error(L, "Unknown error member");
    return 1;
}

static HostError* newHostError(lua_State* L) {
    auto* error = static_cast<HostError*>(lua_newuserdatatagged(L, sizeof(HostError), errorTag));
    *error = {};
    lua_getref(L, heap(L)->errorMeta);
    lua_setmetatable(L, -2);
    return error;
}

/// At the bottom of the stack of a method that a script function finishes.
static char delegated;

/// The scheduler resumes a suspended callback with its outcome: `true` and the results, or `false`,
/// a message, a code and a category. No value means success without results. A script function that
/// has returned left its results above the mark instead.
static int resumed(lua_State* L, int) {
    const int count = lua_gettop(L);
    if (count && lua_tolightuserdata(L, 1) == &delegated) return count - 1;
    if (!count || lua_toboolean(L, 1)) return count ? count - 1 : 0;
    auto* error = newHostError(L);
    std::snprintf(error->failure.message, sizeof(Failure::message), "%s", lua_tostring(L, 2));
    std::snprintf(error->failure.code, sizeof(Failure::code), "%s", lua_tostring(L, 3));
    error->failure.category = lua_tointeger(L, 4);
    lua_error(L);
}

/// Call D. `member` is the property that a metamethod accesses, and zero otherwise.
static int enter(lua_State* L, const CallbackData* entry, int member = 0) {
    char message[sizeof(Failure::message)]; // written only for a failure
    Heap* h = heap(L);
    const bool hosting = h->hosting;
    h->hosting = true;
    int n = entry->entry(entry->context, L, member, message, sizeof(message));
    h->hosting = hosting;
    h->unread -= callbackChecks;

    if (n == suspendedResult) {
        lua_settop(L, 0); // `resumed` then finds only the outcome
        return lua_yield(L, 0);
    }
    if (n < 0) {
        // A call that must end gets no memory for the error, so its innermost frames go ahead.
        if ((h->expired || cancelled(h)) && h->trace && !h->trace[0])
            std::snprintf(h->trace, h->traceSize, "%s", h->pendingSite.trace);
        auto* error = newHostError(L);
        error->site = h->pendingSite;
        error->failure.category = -(n + 1);
        memcpy(error->failure.message, message, sizeof(message));
        memcpy(error->failure.code, h->pendingSite.code, sizeof(Failure::code));
        lua_error(L);
    }
    return n;
}

/// Fit the collector to the room below the limit, of which Luau knows nothing. By default it lets the
/// heap double between two cycles, and garbage would then reach the limit first. With little room it
/// starts the next cycle earlier and works faster for each byte that the script allocates.
static void pace(lua_State* L) {
    const Heap* h = heap(L);
    const double used = double(std::max<size_t>(h->current, 1));
    const double room = h->current < h->limit ? double(h->limit - h->current) : 1;
    lua_gc(L, LUA_GCSETGOAL, 100 + int(std::min(100.0, 50 * room / used)));
    lua_gc(L, LUA_GCSETSTEPMUL, int(std::clamp(400 * used / room, 200.0, 20000.0)));
}

static int loadOnThread(lua_State* L) {
    auto* op = static_cast<Operation*>(lua_touserdata(L, 1));
    luaL_sandboxthread(L);
    // luau_load evaluates member imports such as `host.value` once and caches the
    // result if the environment is safe by then. A host global can expose mutable
    // native properties, so every import stays unresolved and is read at runtime.
    // Built-in calls and iteration use their fast paths once the chunk is loaded.
    lua_setsafeenv(L, LUA_GLOBALSINDEX, false);
    if (luau_load(L, op->name, op->data, op->size, 0)) {
        // The linked compiler produced the bytecode, so only memory can be missing.
        heap(L)->exhausted = true;
        lua_error(L);
    }
    lua_setsafeenv(L, LUA_GLOBALSINDEX, true);
    op->slot = lua_ref(L, -1);
    return 0;
}

static int invoke(lua_State* L) {
    return enter(L, static_cast<CallbackData*>(lua_touserdata(L, lua_upvalueindex(1))));
}

/// The callback behind a function that `closure` made, or null for any other function.
static const CallbackData* callbackOf(lua_State* L, int index) {
    if (lua_tocfunction(L, index) != invoke) return nullptr;
    lua_getupvalue(L, index, 1);
    const auto* entry = static_cast<CallbackData*>(lua_touserdata(L, -1));
    lua_pop(L, 1);
    return entry;
}

// Upvalues of the metamethods of a type. The members are a private table of names. A method is a
// function there, and a property the positive number that the host knows it by.
constexpr int typeMembers = 1, typeAccess = 2;

/// Ask the host for a member: the property to read, the negated number of the one to write, or zero for
/// a name that does not serve.
static int access(lua_State* L, int number) {
    return enter(L, static_cast<CallbackData*>(lua_touserdata(L, lua_upvalueindex(typeAccess))), number);
}

/// `object.name`
static int readMember(lua_State* L) {
    lua_pushvalue(L, 2);
    const int type = lua_rawget(L, lua_upvalueindex(typeMembers));
    if (type == LUA_TFUNCTION) return 1;
    const int number = type == LUA_TNUMBER ? int(lua_tonumber(L, 3)) : 0;
    lua_settop(L, 2);
    return access(L, number);
}

/// `object.name = value`
static int writeMember(lua_State* L) {
    lua_pushvalue(L, 2);
    const int type = lua_rawget(L, lua_upvalueindex(typeMembers));
    const int number = type == LUA_TNUMBER ? int(lua_tonumber(L, 4)) : 0;
    lua_settop(L, 3);
    return access(L, -number);
}

/// `object:name(...)`. A method of the host is entered from here. Without this Luau would ask for the
/// member first. A script function runs so that it can wait.
static int callMember(lua_State* L) {
    const char* name = lua_namecallatom(L, nullptr);
    if (!name) luaL_error(L, "Expected a method call");
    if (lua_rawgetfield(L, lua_upvalueindex(typeMembers), name) == LUA_TFUNCTION) {
        if (const auto* entry = callbackOf(L, -1)) {
            lua_pop(L, 1);
            return enter(L, entry);
        }
    } else {
        // A property can hold a function. For a name that does not exist this raises the error.
        lua_pop(L, 1);
        lua_getfield(L, 1, name);
    }
    lua_insert(L, 1);
    lua_pushlightuserdata(L, &delegated);
    lua_insert(L, 1);
    return lua_callyieldable(L, lua_gettop(L) - 2, LUA_MULTRET);
}

/// The metatable of a type, from its members, the function of the host that accesses them and the one that
/// describes a value.
static int typeMeta(lua_State* L, const char* name) {
    const auto metamethod = [&](const char* name, lua_CFunction function, lua_Continuation next) {
        lua_pushvalue(L, 2);
        lua_getupvalue(L, 3, 1);
        lua_pushcclosurek(L, function, nullptr, 2, next);
        lua_rawsetfield(L, 5, name);
    };
    lua_createtable(L, 0, 6);
    metamethod("__index", readMember, nullptr);
    metamethod("__newindex", writeMember, nullptr);
    metamethod("__namecall", callMember, resumed);
    lua_pushliteral(L, "protected");
    lua_rawsetfield(L, -2, "__metatable");
    lua_pushstring(L, name);
    lua_rawsetfield(L, -2, "__type");
    lua_pushvalue(L, 4);
    lua_rawsetfield(L, -2, "__tostring");
    return 1;
}

/// A frozen table from the fields of a record and the values on the stack.
static int record(lua_State* L, const Operation* op) {
    const auto* fields = reinterpret_cast<const RecordField*>(op->data);
    lua_createtable(L, 0, int(op->size));
    const int table = lua_gettop(L);
    int value = 2;
    for (size_t i = 0; i < op->size; ++i) {
        if (fields[i].constant) lua_pushlstring(L, fields[i].constant, fields[i].size);
        else lua_pushvalue(L, value++);
        if (lua_isnil(L, -1)) lua_pop(L, 1); // an absent field
        else lua_rawsetfield(L, table, fields[i].name);
    }
    lua_setreadonly(L, table, true);
    return 1;
}

/// Move the values above `table` into it, from the position after `slot`. A nil leaves a gap.
static void fill(lua_State* L, int table, const Operation* op) {
    for (int value = lua_gettop(L); value > table; --value) lua_rawseti(L, table, op->slot + value - table);
}

/// Move pairs of a key and a value into the table below them.
static void fillPairs(lua_State* L) {
    while (lua_gettop(L) > 2) lua_rawset(L, 2);
}

static void closure(lua_State* L, Operation* op) {
    auto* stored = static_cast<CallbackData*>(lua_newuserdatatagged(L, sizeof(CallbackData), callbackTag));
    *stored = {};
    stored->entry = op->entry;
    stored->context = op->context;
    auto* node = static_cast<Release*>(allocate(heap(L), nullptr, 0, sizeof(Release)));
    if (!node) luaL_error(L, "Callback allocation failed");
    *node = {op->id, 0, nullptr};
    stored->release = node;
    lua_pushcclosurek(L, invoke, nullptr, 1, op->slot ? resumed : nullptr);
}

static int reportThreadError(lua_State* L);

// Identities outgrow the integer keys of Luau. A light userdata holds all their bits.
static void* cacheKey(std::int64_t id) {
    static_assert(sizeof(void*) == sizeof(id));
    return reinterpret_cast<void*>(id);
}

static int dispatch(lua_State* L) {
    auto* op = static_cast<Operation*>(lua_touserdata(L, 1));
    switch (op->code) {
    case OpCode::seal: luaL_sandbox(L); return 0;
    case OpCode::load: {
        lua_State* child = lua_newthread(L);
        int status = lua_cpcall(child, loadOnThread, op);

        if (status) {
            heap(L)->exhausted |= status == LUA_ERRMEM;
            lua_xmove(child, L, 1);
            lua_error(L);
        }

        return 0;
    }
    case OpCode::pushString: lua_pushlstring(L, op->data ? op->data : "", op->size); return 1;
    case OpCode::retain: op->slot = lua_ref(L, 2); return 0;
    case OpCode::setGlobal: lua_setglobal(L, op->name); return 0;
    case OpCode::getGlobal: lua_getglobal(L, op->name); return 1;
    case OpCode::newTable: lua_createtable(L, op->slot, int(op->size)); return 1;
    case OpCode::record: return record(L, op);
    case OpCode::list:
        lua_createtable(L, int(op->size), 0);
        lua_insert(L, 2);
        fill(L, 2, op);
        if (op->id) lua_setreadonly(L, 2, true);
        return 1;
    case OpCode::fill:
        fill(L, 2, op);
        if (op->id) lua_setreadonly(L, 2, true);
        return 0;
    case OpCode::fillPairs:
        fillPairs(L);
        if (op->id) lua_setreadonly(L, 2, true);
        return 0;
    case OpCode::rawGet: lua_rawget(L, 2); return 1;
    case OpCode::rawSet: lua_rawset(L, 2); return 0;
    case OpCode::newBuffer: lua_newbuffer(L, op->size); return 1;
    case OpCode::closure: closure(L, op); return 1;
    case OpCode::hostObject:
    case OpCode::scriptObject: {
        lua_getref(L, heap(L)->wrappers);
        int cache = lua_gettop(L);
        lua_rawgetp(L, cache, cacheKey(op->id));

        if (!lua_isnil(L, -1)) {
            auto* wrapper = static_cast<Wrapper*>(lua_touserdatatagged(L, -1, wrapperTag));
            op->size = wrapper->release ? wrapper->release->serial : 0;
            return 1;
        }

        lua_pop(L, 1);
        auto* wrapper = static_cast<Wrapper*>(lua_newuserdatatagged(L, sizeof(Wrapper), wrapperTag));
        wrapper->id = op->id;
        wrapper->release = nullptr;

        if (op->code == OpCode::scriptObject) {
            Heap* h = heap(L);
            if (h->serial == std::numeric_limits<size_t>::max())
                luaL_error(L, "Native wrapper generation exhausted");
            auto* node = static_cast<Release*>(allocate(h, nullptr, 0, sizeof(Release)));
            if (!node) luaL_error(L, "Native wrapper allocation failed");

            *node = {op->id, ++h->serial, nullptr};
            wrapper->release = node;
            op->size = node->serial;
        }

        lua_pushvalue(L, 2);
        lua_setmetatable(L, -2);
        lua_pushvalue(L, -1);
        lua_rawsetp(L, cache, cacheKey(op->id));
        return 1;
    }
    case OpCode::copyValue: {
        auto* payload = static_cast<char*>(lua_newuserdatatagged(L, sizeof(int) + op->size, copyTag));
        memcpy(payload, &op->slot, sizeof(int));
        memcpy(payload + sizeof(int), op->data, op->size);
        lua_pushvalue(L, 2);
        lua_setmetatable(L, -2);
        return 1;
    }
    case OpCode::threadError: lua_pushcfunction(L, reportThreadError, nullptr); return 1;
    case OpCode::collect:
        pace(L);
        lua_gc(L, LUA_GCCOLLECT, 0);
        return 0;
    case OpCode::freeze: lua_setreadonly(L, 2, true); return 0;
    case OpCode::field: lua_rawgetfield(L, 2, op->name); return 1;
    case OpCode::typeMeta: return typeMeta(L, op->name);
    case OpCode::clone: lua_clonetable(L, 2); return 1;
    case OpCode::managedThread:
        lua_rawgetfield(L, 2, "running");
        op->slot = lua_tothread(L, -1) == L;
        return 0;
    case OpCode::weakKeys:
        lua_newtable(L);
        lua_newtable(L);
        lua_pushliteral(L, "k");
        lua_setfield(L, -2, "__mode");
        lua_setmetatable(L, -2);
        return 1;
    case OpCode::tableMeta: op->slot = lua_getmetatable(L, 2); return 0;
    case OpCode::boundedCount: {
        size_t count = 0;
        for (int at = 0; count < op->size && (at = lua_rawiter(L, 2, at)) >= 0; ++count) lua_pop(L, 2);
        op->size = count;
        return 0;
    }
    default: std::abort();
    }
}

extern "C" void mx_cancellation(lua_State* L, const Token* principal, const Token* task) {
    auto* h = heap(L);
    h->principal = principal;
    h->task = task ? task : &neverRequested;
}

// The interrupt only needs to notice the state eventually, so it pays for no ordering.
static bool requested(const Token* token) { return token->load(std::memory_order_relaxed) == tokenRequested; }

static bool cancelled(Heap* h) { return requested(h->principal) || requested(h->task); }

static bool readClock(Heap* h) {
    const auto left = h->deadline - std::chrono::steady_clock::now();
    h->unread = checksUntilReading(std::chrono::duration_cast<std::chrono::nanoseconds>(left).count());
    return left <= left.zero();
}

static LUAU_FORCEINLINE bool pastDeadline(Heap* h) { return h->unread-- <= 0 && readClock(h); }

/// The running call must end, by cancellation or because its time is over.
static LUAU_FORCEINLINE bool stopping(Heap* h) {
    if (h->ending) return false;
    return cancelled(h) || (h->expired = h->expired || pastDeadline(h));
}

/// Record the frames of a script for the call that will fail, unless an earlier error did. The Luau
/// libraries of the host say nothing about the script, so their frames are left out.
static void writeTrace(lua_State* L, int firstFrame) {
    Heap* h = heap(L);
    if (!h->trace || h->trace[0]) return;
    size_t used = 0;
    for (int frame = firstFrame; frame < firstFrame + 24; ++frame) {
        lua_Debug ar{};
        if (!lua_getinfo(L, frame, "sl", &ar)) break;
        if (!ar.what || ar.what[0] == 'C' || !ar.source) continue;
        if (std::strncmp(ar.source, "@std/", 5) == 0) continue;
        int written = std::snprintf(h->trace + used, h->traceSize - used, "%s%.200s:%d", used ? "\n" : "",
                                    ar.source, ar.currentline);
        if (written < 0 || size_t(written) >= h->traceSize - used) {
            h->trace[used] = 0; // no half frames
            break;
        }
        used += size_t(written);
    }
}

static void interrupt(lua_State* L, int gc) {
    if (gc >= 0) return pace(L);
    Heap* h = heap(L);
    if (h->callDepth && stopping(h)) {
        writeTrace(L, 0);
        luaL_error(L, cancelled(h) ? "Execution cancelled" : "Execution deadline exceeded");
    }
}

static void poll(lua_State* L) { interrupt(L, -1); }

// Luau interrupts scripts at calls and loops, and inside pattern matching. The functions
// below replace the library calls that could otherwise run for seconds on their own.

static int originalFunction(lua_State* L) {
    return reinterpret_cast<lua_CFunction>(lua_tolightuserdata(L, lua_upvalueindex(1)))(L);
}

/// Linear in its input, but another library call can repeat it as a metamethod of its operand.
static int polled(lua_State* L) {
    if (lua_getmetatable(L, 1)) {
        lua_pop(L, 1);
        poll(L);
    }
    return originalFunction(L);
}

/// First occurrence of a text of `size` > 0 bytes in [from, end). A periodic text makes this
/// quadratic, so the work is counted in bytes.
static const char* search(lua_State* L, const char* from, const char* end, const char* text, size_t size) {
    constexpr size_t interval = 1 << 20;
    size_t compared = 0;
    while (size <= size_t(end - from)) {
        const size_t last = size_t(end - from) - size + 1;
        from = static_cast<const char*>(std::memchr(from, text[0], last));
        if (!from) return nullptr;
        if (from[size - 1] == text[size - 1]) {
            if (std::memcmp(from, text, size) == 0) return from;
            if ((compared += size) >= interval) {
                compared = 0;
                poll(L);
            }
        }
        ++from;
    }
    return nullptr;
}

static int stringFind(lua_State* L) {
    size_t length, size;
    const char* subject = luaL_checklstring(L, 1, &length);
    const char* text = luaL_checklstring(L, 2, &size);
    constexpr size_t brief = 1 << 20;
    if (!size || size > length || length <= brief / size) return originalFunction(L);
    if (!lua_toboolean(L, 4) &&
        std::string_view(text, size).find_first_of("^$*+?.([%-") != std::string_view::npos)
        return originalFunction(L); // matching has its own interrupts
    std::int64_t init = luaL_optinteger(L, 3, 1);
    if (init < 0) init += std::int64_t(length) + 1;
    const size_t start = size_t(std::max<std::int64_t>(init, 1)) - 1;
    const char* found = start > length ? nullptr : search(L, subject + start, subject + length, text, size);
    if (!found) {
        lua_pushnil(L);
        return 1;
    }
    lua_pushinteger(L, int(found - subject) + 1);
    lua_pushinteger(L, int(found - subject + size));
    return 2;
}

/// Creating a string compares it with every other one of the same hash. A script can
/// construct as many of those as fit in its memory.
static int stringSplit(lua_State* L) {
    size_t length, size;
    const char* from = luaL_checklstring(L, 1, &length);
    const char* separator = luaL_optlstring(L, 2, ",", &size);
    const char* end = from + length;
    const auto pieces = !size ? length : size == 1 ? size_t(std::count(from, end, separator[0])) + 1 : 0;
    lua_createtable(L, int(pieces), 0);

    for (int count = 0;;) {
        const char* next = end;
        if (!size) {
            if (from == end) return 1;
            next = from + 1;
        } else if (const char* found = search(L, from, end, separator, size)) next = found;
        lua_pushlstring(L, from, size_t(next - from));
        lua_rawseti(L, -2, ++count);
        if (size && next == end) return 1;
        from = next + size;
        if (count % 16 == 0) poll(L);
    }
}

/// A sort that takes at most tens of milliseconds needs no interrupt.
static bool sortsBriefly(lua_State* L) {
    const std::uint64_t count = std::uint64_t(lua_objlen(L, 1));
    std::uint64_t rounds = 1;
    while (count >> rounds) ++rounds;
    auto brief = [=](std::uint64_t longest) {
        constexpr std::uint64_t budget = std::uint64_t(1) << 25; // nanoseconds
        return count * rounds * (6 + longest / 16) <= budget;
    };

    // No string is longer than the largest block that this heap ever held.
    if (brief(heap(L)->largest)) return true;
    if (!brief(0)) return false;
    std::uint64_t longest = 0;

    for (std::uint64_t i = 1; i <= count; ++i) {
        const int type = lua_rawgeti(L, 1, int(i));
        const size_t size = type == LUA_TSTRING ? size_t(lua_objlen(L, -1)) : 0;
        lua_pop(L, 1);
        if (type != LUA_TSTRING && type != LUA_TNUMBER) return false;
        longest = std::max<std::uint64_t>(longest, size);
    }

    return brief(longest);
}

static int precedes(lua_State* L) {
    poll(L);
    lua_pushboolean(L, lua_lessthan(L, 1, 2));
    return 1;
}

static int precedesNative(lua_State* L) {
    poll(L);
    lua_pushvalue(L, lua_upvalueindex(1));
    lua_insert(L, 1);
    lua_call(L, lua_gettop(L) - 1, 1);
    return 1;
}

static int tableSort(lua_State* L) {
    luaL_checktype(L, 1, LUA_TTABLE);
    if (lua_iscfunction(L, 2)) {
        lua_pushvalue(L, 2);
        lua_pushcclosure(L, precedesNative, "sort", 1);
        lua_replace(L, 2);
    } else if (lua_isnoneornil(L, 2) && !sortsBriefly(L)) {
        lua_settop(L, 1);
        lua_pushcfunction(L, precedes, "sort");
    }
    return originalFunction(L);
}

static void boundLibraries(lua_State* L) {
    const struct {
        const char *library, *name;
        lua_CFunction function;
    } replacements[] = {{"string", "find", stringFind}, {"string", "split", stringSplit},
                        {"table", "sort", tableSort},   {"table", "concat", polled},
                        {"table", "find", polled},      {"table", "clone", polled},
                        {"table", "clear", polled},     {"table", "maxn", polled}};

    for (auto& replacement : replacements) {
        lua_getglobal(L, replacement.library);
        lua_getfield(L, -1, replacement.name);
        lua_CFunction original = lua_tocfunction(L, -1);
        lua_pop(L, 1);
        lua_pushlightuserdata(L, reinterpret_cast<void*>(original));
        lua_pushcclosure(L, replacement.function, replacement.name, 1);
        lua_setfield(L, -2, replacement.name);
        lua_pop(L, 1);
    }

    // Deprecated in favor of loops, which are interrupted.
    lua_getglobal(L, "table");
    for (auto name : {"foreach", "foreachi"}) {
        lua_pushnil(L);
        lua_setfield(L, -2, name);
    }

    lua_pop(L, 1);
}

// The failed coroutine still owns its call frames after resume transfers the error.
static int reportThreadError(lua_State* L) {
    lua_State* co = lua_tothread(L, 1);
    writeTrace(co, 0);
    heap(L)->exhausted = lua_status(co) == LUA_ERRMEM;
    lua_pushvalue(L, 2);
    lua_error(L);
}

static int captureTrace(lua_State* L) {
    writeTrace(L, 1);
    lua_pushvalue(L, 1);
    return 1;
}

/// Slots for the deepest retirement: a function of the Luau libraries, its callback and an operation.
constexpr int reservedStack = 128;

struct Retirement {
    int executors, executor, job; // references, and zero for none
    bool running;
    const char* status;
};

/// Show the end of a task on its handle and return its executor, unless that is idle. This finds only
/// names and keys that exist, so it allocates nothing.
static int retire(lua_State* L) {
    auto* task = static_cast<Retirement*>(lua_touserdata(L, 1));
    if (task->job) {
        lua_getref(L, task->job);
        lua_rawgetfield(L, -1, "cell");
        lua_pushstring(L, task->status);
        lua_rawsetfield(L, -2, "status");
        lua_settop(L, 1);
    }

    lua_getref(L, task->executors);
    lua_rawgetfield(L, 2, "running");
    if (task->executor) lua_getref(L, task->executor);
    else if (task->running) lua_pushvalue(L, 3);
    else return 0;
    lua_State* co = lua_tothread(L, 4);
    if (!co) return 0;
    if (co == lua_tothread(L, 3)) {
        lua_pushboolean(L, false);
        lua_rawsetfield(L, 2, "running");
    }

    // An idle executor finished the task and belongs to nobody.
    lua_rawgetfield(L, 2, "idle");
    for (int at = 1; lua_rawgeti(L, 5, at) == LUA_TTHREAD; ++at) {
        if (lua_tothread(L, -1) == co) return 0;
        lua_pop(L, 1);
    }

    const int status = lua_costatus(L, co);
    if (status == LUA_CORUN || status == LUA_CONOR) luaL_error(L, "Active managed coroutine");
    lua_settop(L, 4);
    return 1;
}

/// Executors have no script finalizers.
static int resetExecutor(lua_State* L) {
    lua_resetthread(lua_tothread(L, 1));
    return 0;
}

static int initialize(lua_State* L) {
    // Without a per-state key Luau's default object formatter can print a host address.
    std::uint64_t key[4];
#if defined(_WIN32)
    if (BCryptGenRandom(nullptr, reinterpret_cast<PUCHAR>(key), sizeof(key),
                        BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0)
#else
    if (getentropy(key, sizeof(key)) != 0)
#endif
        luaL_error(L, "Cannot initialize VM entropy");
    key[3] |= 1; // excludes both upstream identity keys
    lua_setpointerencodekey(L, key[0], key[1], key[2], key[3]);
    lua_setuserdatadtor(L, wrapperTag, collectedWrapper);
    lua_setuserdatadtor(L, callbackTag, collectedCallback);
    lua_callbacks(L)->interrupt = interrupt;
    const luaL_Reg libraries[] = {
        {"", luaopen_base},         {"math", luaopen_math},     {"table", luaopen_table},
        {"string", luaopen_string}, {"utf8", luaopen_utf8},     {"bit32", luaopen_bit32},
        {"vector", luaopen_vector}, {"buffer", luaopen_buffer}, {"coroutine", luaopen_coroutine}};

    for (auto lib : libraries) {
        lua_pushcfunction(L, lib.func, nullptr);
        lua_pushstring(L, lib.name);
        lua_call(L, 1, 0);
    }

    boundLibraries(L);
    // Managed thread reset must never invoke an arbitrary finalizer.
    lua_getglobal(L, "coroutine");
    lua_pushnil(L);
    lua_setfield(L, -2, "finally");
    lua_pop(L, 1);

    for (auto name : {"getfenv", "setfenv", "newproxy", "gcinfo", "print", "collectgarbage"}) {
        lua_pushnil(L);
        lua_setglobal(L, name);
    }

    lua_pushvector(L, 0, 0, 0);
    if (lua_getmetatable(L, -1)) {
        lua_setreadonly(L, -1, true);
        lua_pop(L, 1);
    }

    lua_pop(L, 1);
    lua_newtable(L);
    lua_newtable(L);
    lua_pushliteral(L, "v");
    lua_setfield(L, -2, "__mode");
    lua_setmetatable(L, -2);
    heap(L)->wrappers = lua_ref(L, -1);
    lua_pop(L, 1);
    lua_newtable(L);
    lua_pushcfunction(L, errorString, nullptr);
    lua_setfield(L, -2, "__tostring");
    lua_pushcfunction(L, errorMember, nullptr);
    lua_setfield(L, -2, "__index");
    lua_pushliteral(L, "HostError");
    lua_setfield(L, -2, "__type");
    lua_pushliteral(L, "protected");
    lua_setfield(L, -2, "__metatable");
    lua_setreadonly(L, -1, true);
    heap(L)->errorMeta = lua_ref(L, -1);
    lua_pop(L, 1);
    lua_pushcfunction(L, captureTrace, nullptr);
    heap(L)->handler = lua_ref(L, -1);
    lua_pop(L, 1);
    lua_pushcfunction(L, dispatch, nullptr);
    heap(L)->dispatch = lua_ref(L, -1);
    lua_pushcfunction(L, retire, nullptr);
    heap(L)->retirement = lua_ref(L, -1);
    lua_pushcfunction(L, resetExecutor, nullptr);
    heap(L)->reset = lua_ref(L, -1);

    lua_State* reserve = lua_newthread(L);
    lua_ref(L, -1);
    if (!lua_checkstack(reserve, reservedStack)) luaL_error(L, "Stack reservation failed");
    heap(L)->reserve = reserve;
    return 0;
}

extern "C" lua_State* mx_open(size_t limit, size_t failAt) {
    configure();
    auto* h = new (std::nothrow) Heap{};
    if (!h) return nullptr;
    h->limit = limit;
    h->failAt = failAt;
    h->principal = h->task = &neverRequested;
    lua_State* L = lua_newstate(allocate, h);
    if (L && lua_cpcall(L, initialize, nullptr) == 0) return L;
    if (L) lua_close(L);
    if (h->current) std::abort();
    delete h;
    return nullptr;
}

extern "C" void mx_close(lua_State* L) {
    Heap* h = heap(L);
    lua_close(L);
    std::int64_t id;
    size_t serial;
    while (popRelease(h, &id, &serial)) {}
    if (h->current) std::abort();
    delete h;
}

extern "C" size_t mx_attempts(lua_State* L) { return heap(L)->attempts; }
extern "C" void mx_fail(lua_State* L, size_t ordinal) { heap(L)->failAt = ordinal; }

static int fail(Heap* h, int status, const char* text) {
    h->failure.category = uncategorized;
    h->failure.code[0] = 0;
    std::snprintf(h->failure.message, sizeof(h->failure.message), "%s", text);
    return status;
}

static int finish(lua_State* L, int status, int base) {
    if (!status) return 0;
    auto& failure = heap(L)->failure;
    if (auto* error = lua_gettop(L) > base ? hostError(L, -1) : nullptr) {
        failure = error->failure;
    } else if (lua_gettop(L) > base && lua_type(L, -1) == LUA_TSTRING) {
        fail(heap(L), status, "");
        size_t length;
        const char* text = lua_tolstring(L, -1, &length);
        length = std::min(length, sizeof(failure.message) - 1);
        memcpy(failure.message, text, length);
        failure.message[length] = 0;
    } else if (lua_gettop(L) > base) {
        fail(heap(L), status, "");
        std::snprintf(failure.message, sizeof(failure.message), "Raised a value of type %s",
                      luaL_typename(L, -1));
    } else fail(heap(L), status, "VM operation failed");
    lua_settop(L, base);
    return status;
}

extern "C" const char* mx_failure(lua_State* L, int* category, const char** code) {
    *category = heap(L)->failure.category;
    *code = heap(L)->failure.code;
    return heap(L)->failure.message;
}

/// Admit script-controlled work. The outermost admission fixes the deadline for all inside it.
class Admission {
public:
    Admission(Heap* h, std::int64_t nanoseconds) : h(h), hosting(h->hosting) {
        h->hosting = false;
        if (h->callDepth++) return;
        h->expired = false;
        h->unread = checksUntilReading(nanoseconds);
        h->deadline = std::chrono::steady_clock::now() + std::chrono::nanoseconds(nanoseconds);
    }
    ~Admission() {
        --h->callDepth;
        h->hosting = hosting;
    }
    Admission(const Admission&) = delete;

private:
    Heap* h;
    bool hosting;
};

/// Report cancellation of the VM or the task, whichever reaches further.
static int stopCancelled(lua_State* L, int base) {
    Heap* h = heap(L);
    lua_settop(L, base);
    return fail(h, statusCancelled, requested(h->principal) ? "VM execution cancelled" : "Task cancelled");
}

static int stopExpired(lua_State* L, int base) {
    lua_settop(L, base);
    return fail(heap(L), statusTimeout, "Execution deadline exceeded");
}

/// An error that crosses from one coroutine to another loses its status, so `exhausted` carries it.
static LUAU_FORCEINLINE int protectedCall(Heap* h, lua_State* L, int args, int handler) {
    const int status = lua_pcall(L, args, LUA_MULTRET, handler);
    return status && std::exchange(h->exhausted, false) ? LUA_ERRMEM : status;
}

extern "C" int mx_op(lua_State* L, Operation* op, int args) {
    int base = lua_gettop(L) - args;
    if (!lua_checkstack(L, 2)) {
        lua_settop(L, base);
        return fail(heap(L), LUA_ERRMEM, "Stack reservation failed");
    }
    lua_getref(L, heap(L)->dispatch);
    lua_insert(L, base + 1);
    lua_pushlightuserdata(L, op);
    lua_insert(L, base + 2);
    if (op->code != OpCode::load) return finish(L, lua_pcall(L, args + 1, LUA_MULTRET, 0), base);
    Heap* h = heap(L);
    Admission admission(h, op->id);
    int status = protectedCall(h, L, args + 1, 0);
    if (status && cancelled(h)) return stopCancelled(L, base);
    if (status && h->expired) return stopExpired(L, base);
    return finish(L, status, base);
}

/// A stack that exists already, so that whatever ends something needs no memory for its frames. The
/// collector does not shrink it, because the base frame claims the slots.
extern "C" lua_State* mx_reserve(lua_State* L) { return heap(L)->reserve; }

/// Let what follows end something whatever happened to the VM: neither a cancellation nor a deadline
/// stops it. Return the previous setting.
extern "C" int mx_shelter(lua_State* L, int on) { return std::exchange(heap(L)->ending, on != 0); }

/// Where the bridge notes that the limit refused an allocation. The owner clears the mark. It asks after
/// every task, so it reads the memory without a call.
extern "C" bool* mx_refused(lua_State* L) { return &heap(L)->refused; }

/// End a task that did not end by itself. A full heap does not prevent it.
extern "C" int mx_retire(lua_State* L, int executors, int executor, int running, int job,
                         const char* status) {
    Heap* h = heap(L);
    L = h->reserve;
    const int base = lua_gettop(L);
    Retirement task{executors, executor, job, running != 0, status};
    lua_getref(L, h->retirement);
    lua_pushlightuserdata(L, &task);
    int failure = lua_pcall(L, 1, 1, 0);
    if (!failure && !lua_isnil(L, -1)) {
        lua_getref(L, h->reset);
        lua_insert(L, -2);
        Shrinking permission(h);
        failure = lua_pcall(L, 1, 0, 0);
    }
    if (failure) return finish(L, failure, base);
    lua_settop(L, base);
    return 0;
}

// Called by D only while returning a recoverable callback failure. No VM
// allocation, stack change or user code can intervene before invoke copies it.
extern "C" void mx_failure_site(lua_State* L, const char* code, size_t codeSize, const char* source,
                                size_t sourceSize, const char* trace, size_t traceSize) {
    auto store = [](auto& field, const char* text, size_t size) {
        size = std::min(size, sizeof(field) - 1);
        if (size) std::memcpy(field, text, size);
        field[size] = 0;
    };
    auto& site = heap(L)->pendingSite;
    store(site.code, code, codeSize);
    store(site.source, source, sourceSize);
    store(site.trace, trace, traceSize);
}

extern "C" int mx_call(lua_State* L, int args, std::int64_t nanoseconds, char* trace, size_t traceSize,
                       char* source, size_t sourceSize) {
    if (!trace || !traceSize || !source || !sourceSize) std::abort();
    source[0] = 0;
    trace[0] = 0;
    int base = lua_gettop(L) - args - 1;
    Heap* h = heap(L);
    if (!h->ending && cancelled(h)) return stopCancelled(L, base);

    if (!lua_checkstack(L, 1)) {
        lua_settop(L, base);
        return fail(h, LUA_ERRMEM, "Stack reservation failed");
    }

    lua_getref(L, h->handler);
    lua_insert(L, base + 1);
    auto* previousTrace = h->trace;
    size_t previousSize = h->traceSize;
    h->trace = trace;
    h->traceSize = traceSize;
    Admission admission(h, nanoseconds);
    int status = protectedCall(h, L, args, base + 1);
    h->trace = previousTrace;
    h->traceSize = previousSize;
    lua_remove(L, base + 1);
    if (!h->ending && cancelled(h)) return stopCancelled(L, base);

    if (!h->ending && (h->expired || std::chrono::steady_clock::now() >= h->deadline)) {
        h->expired = true;
        return stopExpired(L, base);
    }

    if (status && lua_gettop(L) > base) {
        if (auto* error = hostError(L, -1)) {
            // A site without frames, such as a module that does not compile, names only its source.
            if (error->site.trace[0]) std::snprintf(trace, traceSize, "%s", error->site.trace);
            else std::snprintf(source, sourceSize, "%s", error->site.source);
        }
    }

    return finish(L, status, base);
}
extern "C" void mx_getref(lua_State* L, int slot) { lua_getref(L, slot); }

/// Declared as CompileStatus in native.d.
enum CompileStatus : int { compiled, rejected, exhausted, failed };

// Keep throwing compiler calls inside C++ and publish the native buffer only
// after it is complete. The output allocator is injectable by the native probe.
template <typename AllocateOutput>
static CompileStatus compileNative(const char* data, size_t length, int release, char** bytes, size_t* size,
                                   AllocateOutput allocateOutput) noexcept {
    *bytes = nullptr;
    *size = 0;
    if (!data && length) return failed;
    configure();
    try {
        Luau::CompileOptions options{};
        options.optimizationLevel = release ? 2 : 1;
        options.debugLevel = release ? 1 : 2;
        const std::string result = Luau::compile(std::string(data ? data : "", length), options);
        if (result.empty()) return failed;

        auto* copy = static_cast<char*>(allocateOutput(result.size()));
        if (!copy) return exhausted;
        std::memcpy(copy, result.data(), result.size());
        *bytes = copy;
        *size = result.size();
        return result.front() == '\0' ? rejected : compiled;
    } catch (const std::bad_alloc&) { return exhausted; } catch (...) {
        return failed;
    }
}

extern "C" CompileStatus mx_compile(const char* data, size_t length, int release, char** bytes,
                                    size_t* size) noexcept {
    return compileNative(data, length, release, bytes, size, [](size_t count) { return std::malloc(count); });
}
extern "C" void mx_free(void* p) { std::free(p); }

/// Write a number the way `tostring` does and return the length.
extern "C" size_t mx_number(double value, char* text, size_t capacity) {
    if (capacity < LUAI_MAXNUM2STR) std::abort();
    return size_t(luai_num2str(text, value) - text);
}

extern "C" const char* mx_revision() { return MEYKO_LUAU_REVISION; }

extern "C" size_t mx_layout(unsigned index) {
    const size_t layout[] = {sizeof(Operation),
                             alignof(Operation),
                             offsetof(Operation, data),
                             offsetof(Operation, size),
                             offsetof(Operation, name),
                             offsetof(Operation, context),
                             offsetof(Operation, entry),
                             offsetof(Operation, id),
                             offsetof(Operation, code),
                             offsetof(Operation, slot),
                             sizeof(lua_Number),
                             sizeof(void*),
                             LUA_VECTOR_SIZE,
                             sizeof(LUA_VECTOR_TYPE),
                             LUA_TNIL,
                             LUA_TBOOLEAN,
                             LUA_TNUMBER,
                             LUA_TVECTOR,
                             LUA_TSTRING,
                             LUA_TTABLE,
                             LUA_TFUNCTION,
                             LUA_TUSERDATA,
                             LUA_TTHREAD,
                             LUA_TBUFFER,
                             LUA_ERRMEM,
                             LUA_USE_LONGJMP,
                             size_t(statusTimeout),
                             size_t(statusCancelled),
                             rejected,
                             exhausted,
                             failed,
                             sizeof(Token),
                             alignof(Token),
                             tokenRequested,
                             size_t(OpCode::seal),
                             size_t(OpCode::load),
                             size_t(OpCode::pushString),
                             size_t(OpCode::retain),
                             size_t(OpCode::setGlobal),
                             size_t(OpCode::getGlobal),
                             size_t(OpCode::newTable),
                             size_t(OpCode::rawGet),
                             size_t(OpCode::rawSet),
                             size_t(OpCode::newBuffer),
                             size_t(OpCode::closure),
                             size_t(OpCode::hostObject),
                             size_t(OpCode::collect),
                             size_t(OpCode::scriptObject),
                             size_t(OpCode::freeze),
                             size_t(OpCode::copyValue),
                             size_t(OpCode::threadError),
                             size_t(OpCode::weakKeys),
                             size_t(OpCode::tableMeta),
                             size_t(OpCode::boundedCount),
                             size_t(OpCode::managedThread),
                             size_t(OpCode::field),
                             size_t(OpCode::typeMeta),
                             size_t(OpCode::clone),
                             size_t(OpCode::record),
                             size_t(OpCode::list),
                             size_t(OpCode::fill),
                             size_t(OpCode::fillPairs),
                             sizeof(RecordField),
                             offsetof(RecordField, constant),
                             offsetof(RecordField, size),
                             size_t(suspendedResult)};
    return index < sizeof(layout) / sizeof(*layout) ? layout[index] : size_t(-1);
}

extern "C" std::int64_t mx_object(lua_State* L, int index) {
    auto* wrapper = static_cast<Wrapper*>(lua_touserdatatagged(L, index, wrapperTag));
    return wrapper ? wrapper->id : 0;
}

/// The message of a host error, or null for any other value.
extern "C" const char* mx_errortext(lua_State* L, int index) {
    const auto* error = hostError(L, index);
    return error ? error->failure.message : nullptr;
}

/// The type slot of a copied value, or zero for any other value.
extern "C" int mx_copytype(lua_State* L, int index) {
    auto* payload = lua_touserdatatagged(L, index, copyTag);
    int type = 0;
    if (payload) memcpy(&type, payload, sizeof(int));
    return type;
}

// The "s" query reads metadata only. It never requests a closure on the stack.
extern "C" const char* mx_caller(lua_State* L) {
    lua_Debug ar{};
    for (int level = 1; level < 256 && lua_getinfo(L, level, "s", &ar); ++level)
        if (ar.what[0] != 'C') return ar.source;
    return nullptr;
}
extern "C" size_t mx_current(lua_State* L) { return heap(L)->current; }
extern "C" size_t mx_peak(lua_State* L) { return heap(L)->peak; }

extern "C" int mx_copyvalue(lua_State* L, int index, int type, void* destination, size_t size) {
    auto* payload = static_cast<const char*>(lua_touserdatatagged(L, index, copyTag));
    if (!payload || size_t(lua_objlen(L, index)) != sizeof(int) + size) return 0;
    int actual;
    memcpy(&actual, payload, sizeof(int));
    if (type != actual) return 0;
    if (destination) memcpy(destination, payload + sizeof(int), size);
    return 1;
}
