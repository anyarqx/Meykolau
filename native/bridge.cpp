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
#if defined(_WIN32)
#define NOMINMAX
#include <windows.h>
#include <bcrypt.h>
#else
#include <sys/random.h>
#include <time.h>
#include <unistd.h>
#endif

// Corrections that upstream still ships turned off. The linker reports a removed flag.
// - ConstantRecordFix: release compilation gives the wrong value to a conditional
//   expression with a table branch inside an unrolled loop.
// - NoOverflows: scripts reach signed overflow and oversized shifts through bit32 and
//   buffer arguments. bit32.extract then returns a value instead of raising an error.
LUAU_FASTFLAG(LuauCompileConstantRecordFix)
LUAU_FASTFLAG(LuauCompileNoOverflows)
LUAU_FASTFLAG(LuauNoOverflows)

// Upstream registers flags during static initialization, so select them on first use.
static void configure() {
    static const bool configured = [] {
        FFlag::LuauCompileConstantRecordFix.value = true;
        FFlag::LuauCompileNoOverflows.value = true;
        FFlag::LuauNoOverflows.value = true;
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
using Entry = int (*)(void*, lua_State*, char*, size_t);
// Declared in the same order in native.d. mx_layout compares both.
enum class OpCode : int {
    seal, load, pushString, retain, setGlobal, getGlobal, newTable, rawGet, rawSet,
    newBuffer, closure, hostObject, collect, scriptObject, freeze, copyValue,
    threadError, weakKeys, tableMeta, boundedCount, retireThread,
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
};

struct FailureSite {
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
    unsigned skipped;
    bool expired;
    bool hosting; // a D callback is running, and it finishes what it started
    size_t serial;
    Release* released;
    const Token* principal;
    const Token* task;
    Failure failure;
    FailureSite pendingSite;
};

static bool stopping(Heap* h);

static void* allocate(void* user, void* block, size_t old, size_t size) {
    auto* h = static_cast<Heap*>(user);
    if (old > h->current)
        std::abort();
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
    if (++h->attempts == h->failAt || size > h->limit - (h->current - old))
        return nullptr;
    // One library call or one load can work for long between two interrupts. Refusing
    // the next page ends it. The caller then reports the deadline, not the memory.
    if (h->callDepth && !h->hosting && stopping(h)) return nullptr;
    void* result = std::realloc(block, size);
    if (result) {
        h->current = h->current - old + size;
        h->peak = std::max(h->peak, h->current);
        h->largest = std::max(h->largest, size);
    }
    return result;
}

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

static int invoke(lua_State* L) {
    auto* entry = static_cast<CallbackData*>(lua_touserdata(L, lua_upvalueindex(1)));
    char message[sizeof(Failure::message)]; // written only for a failure
    Heap* h = heap(L);
    const bool hosting = h->hosting;
    h->hosting = true;
    int n = entry->entry(entry->context, L, message, sizeof(message));
    h->hosting = hosting;
    if (n < 0) {
        auto* error = static_cast<HostError*>(lua_newuserdatatagged(L, sizeof(HostError), errorTag));
        error->site = h->pendingSite;
        error->failure.category = -(n+1);
        memcpy(error->failure.message, message, sizeof(message));
        lua_getref(L, h->errorMeta);
        lua_setmetatable(L, -2);
        lua_error(L);
    }
    return n;
}

static int loadOnThread(lua_State* L) {
    auto* op = static_cast<Operation*>(lua_touserdata(L, 1));
    luaL_sandboxthread(L);
    // luau_load evaluates member imports such as `host.value` once and caches the
    // result if the environment is safe by then. A host global can expose mutable
    // native properties, so every import stays unresolved and is read at runtime.
    // Built-in calls and iteration use their fast paths once the chunk is loaded.
    lua_setsafeenv(L, LUA_GLOBALSINDEX, false);
    if (luau_load(L, op->name, op->data, op->size, 0))
        lua_error(L);
    lua_setsafeenv(L, LUA_GLOBALSINDEX, true);
    op->slot = lua_ref(L, -1);
    return 0;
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
    lua_pushcclosure(L, invoke, nullptr, 1);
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
            lua_xmove(child, L, 1);
            lua_error(L);
        }
        return 0;
    }
    case OpCode::pushString: lua_pushlstring(L, op->data ? op->data : "", op->size); return 1;
    case OpCode::retain: op->slot = lua_ref(L, 2); return 0;
    case OpCode::setGlobal: lua_setglobal(L, op->name); return 0;
    case OpCode::getGlobal: lua_getglobal(L, op->name); return 1;
    case OpCode::newTable: lua_newtable(L); return 1;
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
        memcpy(payload+sizeof(int), op->data, op->size);
        lua_pushvalue(L, 2);
        lua_setmetatable(L, -2);
        return 1;
    }
    case OpCode::threadError: lua_pushcfunction(L, reportThreadError, nullptr); return 1;
    case OpCode::collect: lua_gc(L, LUA_GCCOLLECT, 0); return 0;
    case OpCode::freeze: lua_setreadonly(L, 2, true); return 0;
    case OpCode::retireThread: {
        // Private weak-key driver map. Its threads have no script finalizers.
        lua_pushvalue(L, 3);
        lua_rawget(L, 2);
        lua_State* co = lua_tothread(L, -1);
        if (!co) luaL_error(L, "Missing managed coroutine");
        int status = lua_costatus(L, co);
        if (status == LUA_CORUN || status == LUA_CONOR) luaL_error(L, "Active managed coroutine");
        lua_resetthread(co);
        lua_pushvalue(L, 3);
        lua_pushnil(L);
        lua_rawset(L, 2);
        return 0;
    }
    case OpCode::weakKeys:
        lua_newtable(L);
        lua_newtable(L);
        lua_pushliteral(L, "k");
        lua_setfield(L, -2, "__mode");
        lua_setmetatable(L, -2);
        return 1;
    case OpCode::tableMeta:
        op->slot = lua_getmetatable(L, 2);
        return 0;
    case OpCode::boundedCount: {
        size_t count = 0;
        for (int at = 0; count < op->size && (at = lua_rawiter(L, 2, at)) >= 0; ++count)
            lua_pop(L, 2);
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
static bool requested(const Token* token) {
    return token->load(std::memory_order_relaxed) == tokenRequested;
}

static bool cancelled(Heap* h) {
    return requested(h->principal) || requested(h->task);
}

#if defined(CLOCK_MONOTONIC_COARSE)
static int readTick(timespec* now) { return clock_gettime(CLOCK_MONOTONIC_COARSE, now); }

// The kernel advances this clock on its own tick, on the same time base as
// steady_clock. It lags and never leads, so a tick that is far from the deadline
// can only postpone a precise reading. The margin covers the usual lag. The count
// bounds the postponement when the tick is late or stopped.
template<typename ReadTick>
static bool farFromDeadline(Heap* h, ReadTick read) {
    constexpr unsigned maxSkipped = 63;
    constexpr std::chrono::milliseconds margin{16};
    timespec now;
    if (h->skipped >= maxSkipped || read(&now) != 0) return false;
    const auto tick = std::chrono::seconds(now.tv_sec) + std::chrono::nanoseconds(now.tv_nsec);
    if (tick + margin >= h->deadline.time_since_epoch()) return false;
    ++h->skipped;
    return true;
}
#endif

static LUAU_FORCEINLINE bool pastDeadline(Heap* h) {
#if defined(CLOCK_MONOTONIC_COARSE)
    if (farFromDeadline(h, readTick)) return false;
    h->skipped = 0;
#endif
    return std::chrono::steady_clock::now() >= h->deadline;
}

/// The running call must end, by cancellation or because its time is over.
static LUAU_FORCEINLINE bool stopping(Heap* h) {
    return cancelled(h) || (h->expired = h->expired || pastDeadline(h));
}

static void interrupt(lua_State* L, int gc) {
    if (gc >= 0) return;
    Heap* h = heap(L);
    if (h->callDepth && stopping(h))
        luaL_error(L, cancelled(h) ? "Execution cancelled" : "Execution deadline exceeded");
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
    if (!lua_toboolean(L, 4) && std::string_view(text, size).find_first_of("^$*+?.([%-") != std::string_view::npos)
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
        } else if (const char* found = search(L, from, end, separator, size))
            next = found;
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
    const struct { const char *library, *name; lua_CFunction function; } replacements[] = {
        {"string", "find", stringFind}, {"string", "split", stringSplit},
        {"table", "sort", tableSort}, {"table", "concat", polled}, {"table", "find", polled},
        {"table", "clone", polled}, {"table", "clear", polled}, {"table", "maxn", polled}};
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

static void writeTrace(lua_State* L, int firstFrame) {
    Heap* h = heap(L);
    if (!h->trace || h->trace[0]) return;
    size_t used = 0;
    for (int frame=firstFrame; frame<firstFrame+24; ++frame) {
        lua_Debug ar{};
        if (!lua_getinfo(L, frame, "sl", &ar)) break;
        if (!ar.what || ar.what[0]=='C' || !ar.source) continue;
        int written = std::snprintf(h->trace+used, h->traceSize-used, "%s%.160s:%d",
            used ? "\n" : "", ar.source, ar.currentline);
        if (written < 0 || size_t(written) >= h->traceSize-used) break;
        used += size_t(written);
    }
}
// The failed coroutine still owns its call frames after resume transfers the error.
static int reportThreadError(lua_State* L) {
    writeTrace(lua_tothread(L, 1), 0);
    lua_pushvalue(L, 2);
    lua_error(L);
}

static int captureTrace(lua_State* L) {
    writeTrace(L, 1);
    lua_pushvalue(L, 1);
    return 1;
}

static int initialize(lua_State* L) {
    // Without a per-state key Luau's default object formatter can print a host address.
    std::uint64_t key[4];
#if defined(_WIN32)
    if (BCryptGenRandom(nullptr, reinterpret_cast<PUCHAR>(key), sizeof(key), BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0)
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
        {"", luaopen_base}, {"math", luaopen_math}, {"table", luaopen_table},
        {"string", luaopen_string}, {"utf8", luaopen_utf8}, {"bit32", luaopen_bit32},
        {"vector", luaopen_vector}, {"buffer", luaopen_buffer}, {"coroutine", luaopen_coroutine}
    };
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
    std::snprintf(h->failure.message, sizeof(h->failure.message), "%s", text);
    return status;
}

static int finish(lua_State* L, int status, int base) {
    if (!status) return 0;
    auto& failure = heap(L)->failure;
    if (auto* error = lua_gettop(L) > base ? hostError(L, -1) : nullptr) {
        failure = error->failure;
    } else if (lua_gettop(L) > base && lua_type(L, -1) == LUA_TSTRING) {
        size_t length;
        const char* text = lua_tolstring(L, -1, &length);
        length = std::min(length, sizeof(failure.message)-1);
        memcpy(failure.message, text, length);
        failure.message[length] = 0;
        failure.category = uncategorized;
    } else if (lua_gettop(L) > base) {
        failure.category = uncategorized;
        std::snprintf(failure.message, sizeof(failure.message), "Raised a value of type %s", luaL_typename(L, -1));
    } else
        fail(heap(L), status, "VM operation failed");
    lua_settop(L, base);
    return status;
}

extern "C" const char* mx_failure(lua_State* L, int* category) {
    *category = heap(L)->failure.category;
    return heap(L)->failure.message;
}

/// Admit script-controlled work. The outermost admission fixes the deadline for all inside it.
class Admission {
public:
    Admission(Heap* h, std::int64_t nanoseconds) : h(h), hosting(h->hosting) {
        h->hosting = false;
        if (h->callDepth++) return;
        h->expired = false;
        h->skipped = 0;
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
    int status = lua_pcall(L, args + 1, LUA_MULTRET, 0);
    if (status && cancelled(h)) return stopCancelled(L, base);
    if (status && h->expired) return stopExpired(L, base);
    return finish(L, status, base);
}

// Called by D only while returning a recoverable callback failure. No VM
// allocation, stack change or user code can intervene before invoke copies it.
extern "C" void mx_failure_site(lua_State* L, const char* source, size_t sourceSize, const char* trace, size_t traceSize) {
    auto& site = heap(L)->pendingSite;
    size_t n = std::min(sourceSize, sizeof(site.source)-1);
    if (n) std::memcpy(site.source, source, n);
    site.source[n] = 0;
    n = std::min(traceSize, sizeof(site.trace)-1);
    if (n) std::memcpy(site.trace, trace, n);
    site.trace[n] = 0;
}

extern "C" int mx_call(lua_State* L, int args, std::int64_t nanoseconds, char* trace, size_t traceSize,
    char* source, size_t sourceSize) {
    if (!trace || !traceSize || !source || !sourceSize) std::abort();
    source[0] = 0;
    trace[0] = 0;
    int base = lua_gettop(L) - args - 1;
    Heap* h = heap(L);
    if (cancelled(h)) return stopCancelled(L, base);
    if (!lua_checkstack(L, 1)) {
        lua_settop(L, base);
        return fail(h, LUA_ERRMEM, "Stack reservation failed");
    }
    lua_getref(L, h->handler);
    lua_insert(L, base+1);
    auto* previousTrace = h->trace;
    size_t previousSize = h->traceSize;
    h->trace = trace;
    h->traceSize = traceSize;
    Admission admission(h, nanoseconds);
    int status = lua_pcall(L, args, LUA_MULTRET, base+1);
    h->trace = previousTrace;
    h->traceSize = previousSize;
    lua_remove(L, base+1);
    if (cancelled(h)) return stopCancelled(L, base);
    if (h->expired || std::chrono::steady_clock::now() >= h->deadline) {
        h->expired = true;
        return stopExpired(L, base);
    }
    if (status && lua_gettop(L) > base) {
        if (auto* error = hostError(L, -1)) {
            if (error->site.source[0]) std::snprintf(source, sourceSize, "%s", error->site.source);
            if (error->site.trace[0]) std::snprintf(trace, traceSize, "%s", error->site.trace);
        }
    }
    return finish(L, status, base);
}
extern "C" void mx_getref(lua_State* L, int slot) { lua_getref(L, slot); }

/// Declared as CompileStatus in native.d.
enum CompileStatus : int { compiled, rejected, exhausted, failed };

// Keep throwing compiler calls inside C++ and publish the native buffer only
// after it is complete. The output allocator is injectable by the native probe.
template<typename AllocateOutput>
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
    } catch (const std::bad_alloc&) { return exhausted; }
      catch (...) { return failed; }
}

extern "C" CompileStatus mx_compile(const char* data, size_t length, int release, char** bytes, size_t* size) noexcept {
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
    const size_t layout[] = {sizeof(Operation), alignof(Operation), offsetof(Operation, data),
        offsetof(Operation, size), offsetof(Operation, name), offsetof(Operation, context),
        offsetof(Operation, entry), offsetof(Operation, id), offsetof(Operation, code), offsetof(Operation, slot),
        sizeof(lua_Number), sizeof(void*), LUA_VECTOR_SIZE,
        sizeof(LUA_VECTOR_TYPE), LUA_TNIL, LUA_TBOOLEAN, LUA_TNUMBER, LUA_TVECTOR,
        LUA_TSTRING, LUA_TTABLE, LUA_TFUNCTION, LUA_TUSERDATA, LUA_TTHREAD, LUA_TBUFFER, LUA_ERRMEM, LUA_USE_LONGJMP,
        size_t(statusTimeout), size_t(statusCancelled), rejected, exhausted, failed,
        sizeof(Token), alignof(Token), tokenRequested,
        size_t(OpCode::seal), size_t(OpCode::load), size_t(OpCode::pushString),
        size_t(OpCode::retain), size_t(OpCode::setGlobal), size_t(OpCode::getGlobal),
        size_t(OpCode::newTable), size_t(OpCode::rawGet), size_t(OpCode::rawSet),
        size_t(OpCode::newBuffer), size_t(OpCode::closure), size_t(OpCode::hostObject),
        size_t(OpCode::collect), size_t(OpCode::scriptObject),
        size_t(OpCode::freeze), size_t(OpCode::copyValue), size_t(OpCode::threadError),
        size_t(OpCode::weakKeys), size_t(OpCode::tableMeta), size_t(OpCode::boundedCount), size_t(OpCode::retireThread)};
    return index < sizeof(layout)/sizeof(*layout) ? layout[index] : size_t(-1);
}

extern "C" std::int64_t mx_object(lua_State* L, int index) {
    auto* wrapper = static_cast<Wrapper*>(lua_touserdatatagged(L, index, wrapperTag));
    return wrapper ? wrapper->id : 0;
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
    if (!payload || size_t(lua_objlen(L, index)) != sizeof(int)+size) return 0;
    int actual;
    memcpy(&actual, payload, sizeof(int));
    if (type != actual) return 0;
    if (destination) memcpy(destination, payload+sizeof(int), size);
    return 1;
}
