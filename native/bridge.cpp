#include "lua.h"
#include "lualib.h"
#include "Luau/Compiler.h"
#include <algorithm>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstdio>
#include <cstring>
#include <new>
#include <limits>
#include <string>
#if defined(_WIN32)
#define NOMINMAX
#include <windows.h>
#include <bcrypt.h>
#else
#include <sys/random.h>
#include <unistd.h>
#endif

// These records contain no objects requiring unwinding. A pointer to an
// operation lives only for the duration of its synchronous protected call.
using CancelCheck = int (*)(void*);
using Entry = int (*)(void*, lua_State*, char*, size_t);
enum class OpCode : int {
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
};
struct Operation {
    const char* data;
    size_t size;
    const char* name;
    void* context;
    Entry entry;
    OpCode code;
    int slot;
    int category;
    char error[256];
};

struct Release {
    int id;
    size_t serial;
    Release* next;
};

struct Wrapper {
    int id;
    Release* release;
};

struct FailureSite {
    char source[201];
    char trace[1024];
};

struct Heap {
    size_t limit, current, peak, attempts, failAt;
    int dispatch, wrappers, handler, errorMeta;
    char* trace;
    size_t traceSize;
    unsigned callDepth;
    std::chrono::steady_clock::time_point deadline;
    bool expired;
    size_t serial;
    Release* released;
    CancelCheck cancelled;
    void* principal;
    void* task;
    FailureSite pendingSite;
};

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
        void* smaller = size == old ? block : std::realloc(block,size);
        h->current -= old - size;
        return smaller ? smaller : block;
    }
    if (++h->attempts == h->failAt || size > h->limit - (h->current - old))
        return nullptr;
    void* result = std::realloc(block, size);
    if (result) {
        h->current = h->current - old + size;
        h->peak = std::max(h->peak, h->current);
    }
    return result;
}

static Heap* heap(lua_State* L) {
    void* h;
    lua_getallocf(L, &h);
    return static_cast<Heap*>(h);
}

static void collected(lua_State* L, void* payload) {
    auto* node = static_cast<Wrapper*>(payload)->release;
    if (node) {
        Heap* h = heap(L);
        node->next = h->released;
        h->released = node;
    }
}

static bool popRelease(Heap* h, int* id, size_t* serial) {
    auto* node = h->released;
    if (!node) return false;
    *id = node->id;
    *serial = node->serial;
    h->released = node->next;
    allocate(h,node,sizeof(Release),0);
    return true;
}

extern "C" int mx_release(lua_State* L, int* id, size_t* serial) {
    return popRelease(heap(L),id,serial);
}

struct CallbackData {
    Entry entry;
    void* context;
    Release* release;
};

static void collectedCallback(lua_State* L,void* payload) {
    auto* node = static_cast<CallbackData*>(payload)->release;
    if (node) {
        Heap* h = heap(L);
        node->next = h->released;
        h->released = node;
    }
}

struct HostError {
    FailureSite site;
    int category;
    char message[256];
};

static HostError* hostError(lua_State* L,int index) {
    return static_cast<HostError*>(lua_touserdatatagged(L,index,4));
}

static int errorString(lua_State* L) {
    auto* error = hostError(L,1);
    if (!error) luaL_error(L,"Expected host error");
    lua_pushstring(L,error->message);
    return 1;
}

static int invoke(lua_State* L) {
    auto* entry = static_cast<CallbackData*>(lua_touserdata(L, lua_upvalueindex(1)));
    char message[256]{};
    int n = entry->entry(entry->context, L, message, sizeof(message));
    if (n < 0) {
        auto* error = static_cast<HostError*>(lua_newuserdatatagged(L,sizeof(HostError),4));
        error->site = heap(L)->pendingSite;
        error->category = -(n+1);
        memcpy(error->message,message,sizeof(message));
        lua_getref(L,heap(L)->errorMeta);
        lua_setmetatable(L,-2);
        lua_error(L);
    }
    return n;
}

static int loadOnThread(lua_State* L) {
    auto* op = static_cast<Operation*>(lua_touserdata(L, 1));
    luaL_sandboxthread(L);
    // A host global can expose mutable native properties. Resolve member reads at runtime.
    lua_setsafeenv(L, LUA_GLOBALSINDEX, false);
    if (luau_load(L, op->name, op->data, op->size, 0))
        lua_error(L);
    op->slot = lua_ref(L, -1);
    return 0;
}

static void closure(lua_State* L, Operation* op) {
    auto* stored = static_cast<CallbackData*>(lua_newuserdatatagged(L,sizeof(CallbackData),3));
    *stored = {};
    stored->entry = op->entry;
    stored->context = op->context;
    auto* node = static_cast<Release*>(allocate(heap(L),nullptr,0,sizeof(Release)));
    if (!node) luaL_error(L,"Callback allocation failed");
    *node = {op->slot,0,nullptr};
    stored->release = node;
    lua_pushcclosure(L, invoke, nullptr, 1);
}

static int reportThreadError(lua_State* L);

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
    case OpCode::pushString: lua_pushlstring(L, op->data, op->size); return 1;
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
        lua_rawgeti(L, cache, op->slot);
        if (!lua_isnil(L,-1)) {
            auto* wrapper = static_cast<Wrapper*>(lua_touserdatatagged(L,-1,1));
            op->size = wrapper->release ? wrapper->release->serial : 0;
            return 1;
        }
        lua_pop(L,1);
        auto* wrapper = static_cast<Wrapper*>(lua_newuserdatatagged(L,sizeof(Wrapper),1));
        wrapper->id = op->slot;
        wrapper->release = nullptr;
        if (op->code == OpCode::scriptObject) {
            Heap* h = heap(L);
            if (h->serial == std::numeric_limits<size_t>::max())
                luaL_error(L,"Native wrapper generation exhausted");
            auto* node = static_cast<Release*>(allocate(h,nullptr,0,sizeof(Release)));
            if (!node) luaL_error(L,"Native wrapper allocation failed");
            *node = {op->slot,++h->serial,nullptr};
            wrapper->release = node;
            op->size = node->serial;
        }
        lua_pushvalue(L, 2);
        lua_setmetatable(L,-2);
        lua_pushvalue(L,-1);
        lua_rawseti(L,cache,op->slot);
        return 1;
    }
    case OpCode::copyValue: {
        auto* payload = static_cast<char*>(lua_newuserdatatagged(L,sizeof(int)+op->size,2));
        memcpy(payload,&op->slot,sizeof(int));
        memcpy(payload+sizeof(int),op->data,op->size);
        lua_pushvalue(L,2);
        lua_setmetatable(L,-2);
        return 1;
    }
    case OpCode::threadError: lua_pushcfunction(L,reportThreadError,nullptr); return 1;
    case OpCode::collect: lua_gc(L,LUA_GCCOLLECT,0); return 0;
    case OpCode::freeze: lua_setreadonly(L,2,true); return 0;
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
        lua_pushliteral(L,"k");
        lua_setfield(L,-2,"__mode");
        lua_setmetatable(L,-2);
        return 1;
    case OpCode::tableMeta:
        op->slot = lua_getmetatable(L,2);
        return 0;
    case OpCode::boundedCount: {
        size_t count = 0;
        lua_pushnil(L);
        while (count < op->size && lua_next(L,2)) {
            ++count;
            lua_pop(L,1);
        }
        op->size = count;
        return 0;
    }
    case OpCode::next: return lua_next(L,2) ? 2 : 0;
    default: std::abort();
    }
}

extern "C" void mx_cancellation(lua_State* L, CancelCheck check, void* principal, void* task) {
    auto* h = heap(L);
    h->cancelled = check;
    h->principal = principal;
    h->task = task;
}

static bool cancelled(Heap* h) {
    return h->cancelled && (h->cancelled(h->principal) || (h->task && h->cancelled(h->task)));
}

static void interrupt(lua_State* L, int gc) {
    if (gc >= 0) return;
    Heap* h = heap(L);
    if (h->callDepth && cancelled(h)) luaL_error(L,"Execution cancelled");
    if (h->callDepth && (h->expired || std::chrono::steady_clock::now() >= h->deadline)) {
        h->expired = true;
        luaL_error(L, "Execution deadline exceeded");
    }
}

static void writeTrace(lua_State* L, int firstFrame) {
    Heap* h = heap(L);
    if (!h->trace || h->trace[0]) return;
    size_t used = 0;
    for (int frame=firstFrame; frame<firstFrame+24; ++frame) {
        lua_Debug ar{};
        if (!lua_getinfo(L,frame,"sl",&ar)) break;
        if (!ar.what || ar.what[0]=='C' || !ar.source) continue;
        int written = std::snprintf(h->trace+used,h->traceSize-used,"%s%.160s:%d",
            used ? "\n" : "",ar.source,ar.currentline);
        if (written < 0 || size_t(written) >= h->traceSize-used) break;
        used += size_t(written);
    }
}
// The failed coroutine still owns its call frames after resume transfers the error.
static int reportThreadError(lua_State* L) {
    writeTrace(lua_tothread(L,1),0);
    lua_pushvalue(L,2);
    lua_error(L);
}

static int captureTrace(lua_State* L) {
    writeTrace(L,1);
    lua_pushvalue(L,1);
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
    lua_setuserdatadtor(L,1,collected);
    lua_setuserdatadtor(L,3,collectedCallback);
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
    if (lua_getmetatable(L,-1)) {
        lua_setreadonly(L,-1,true);
        lua_pop(L,1);
    }
    lua_pop(L,1);
    lua_newtable(L);
    lua_newtable(L);
    lua_pushliteral(L,"v");
    lua_setfield(L,-2,"__mode");
    lua_setmetatable(L,-2);
    heap(L)->wrappers = lua_ref(L,-1);
    lua_pop(L,1);
    lua_newtable(L);
    lua_pushcfunction(L,errorString,nullptr);
    lua_setfield(L,-2,"__tostring");
    lua_pushliteral(L,"protected");
    lua_setfield(L,-2,"__metatable");
    lua_setreadonly(L,-1,true);
    heap(L)->errorMeta = lua_ref(L,-1);
    lua_pop(L,1);
    lua_pushcfunction(L,captureTrace,nullptr);
    heap(L)->handler = lua_ref(L,-1);
    lua_pop(L,1);
    lua_pushcfunction(L, dispatch, nullptr);
    heap(L)->dispatch = lua_ref(L, -1);
    return 0;
}

extern "C" lua_State* mx_open(size_t limit, size_t failAt) {
    auto* h = new (std::nothrow) Heap{limit, 0, 0, 0, failAt, 0};
    if (!h) return nullptr;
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
    int id;
    size_t serial;
    while (popRelease(h,&id,&serial)) {}
    if (h->current) std::abort();
    delete h;
}

extern "C" size_t mx_attempts(lua_State* L) { return heap(L)->attempts; }
extern "C" void mx_fail(lua_State* L, size_t ordinal) { heap(L)->failAt = ordinal; }

static int finish(lua_State* L, Operation* op, int status, int base) {
    if (!status) return 0;
    const char* text = "VM operation failed";
    size_t length = strlen(text);
    if (lua_gettop(L) > base && lua_type(L, -1) == LUA_TSTRING)
        text = lua_tolstring(L, -1, &length);
    else if (lua_gettop(L) > base) {
        if (auto* error = hostError(L,-1)) {
            text = error->message;
            length = strlen(text);
            op->category = error->category;
        }
    }
    size_t copied = std::min(length, sizeof(op->error) - 1);
    memcpy(op->error, text, copied);
    op->error[copied] = 0;
    lua_settop(L, base);
    return status;
}

extern "C" int mx_op(lua_State* L, Operation* op, int args) {
    op->category = -1;
    int base = lua_gettop(L) - args;
    if (!lua_checkstack(L, 2)) {
        lua_settop(L, base);
        strcpy(op->error, "stack reservation failed");
        return LUA_ERRMEM;
    }
    lua_getref(L, heap(L)->dispatch);
    lua_insert(L, base + 1);
    lua_pushlightuserdata(L, op);
    lua_insert(L, base + 2);
    return finish(L, op, lua_pcall(L, args + 1, LUA_MULTRET, 0), base);
}

// Called by D only while returning a recoverable callback failure. No VM
// allocation, stack change or user code can intervene before invoke copies it.
extern "C" void mx_failure_site(lua_State* L, const char* source, size_t sourceSize, const char* trace, size_t traceSize) {
    auto& site = heap(L)->pendingSite;
    size_t n = std::min(sourceSize,sizeof(site.source)-1);
    if (n) std::memcpy(site.source,source,n);
    site.source[n] = 0;
    n = std::min(traceSize,sizeof(site.trace)-1);
    if (n) std::memcpy(site.trace,trace,n);
    site.trace[n] = 0;
}

extern "C" int mx_call(lua_State* L, Operation* op, int args,long long nanoseconds,char* trace,size_t traceSize,char* source,size_t sourceSize) {
    if (!trace || !traceSize || !source || !sourceSize) std::abort();
    source[0] = 0;
    trace[0] = 0;
    op->category = -1;
    int base = lua_gettop(L) - args - 1;
    Heap* h = heap(L);
    if (cancelled(h)) {
        strcpy(op->error,h->cancelled(h->principal) ? "VM execution cancelled" : "Task cancelled");
        lua_settop(L,base);
        return -1;
    }
    if (!lua_checkstack(L,1)) {
        strcpy(op->error,"Stack reservation failed");
        lua_settop(L,base);
        return LUA_ERRMEM;
    }
    lua_getref(L,h->handler);
    lua_insert(L,base+1);
    auto* previousTrace = h->trace;
    size_t previousSize = h->traceSize;
    h->trace = trace;
    h->traceSize = traceSize;
    if (h->callDepth++ == 0) {
        h->expired = false;
        h->deadline = std::chrono::steady_clock::now() + std::chrono::nanoseconds(nanoseconds);
    }
    int status = lua_pcall(L,args,LUA_MULTRET,base+1);
    h->trace = previousTrace;
    h->traceSize = previousSize;
    lua_remove(L,base+1);
    --h->callDepth;
    if (cancelled(h)) {
        strcpy(op->error,h->cancelled(h->principal) ? "VM execution cancelled" : "Task cancelled");
        lua_settop(L,base);
        return -1;
    }
    if (h->expired || std::chrono::steady_clock::now() >= h->deadline) {
        h->expired = true;
        lua_settop(L,base);
        strcpy(op->error,"Execution deadline exceeded");
        return -2;
    }
    if (status && lua_gettop(L) > base) {
        if (auto* error = hostError(L,-1)) {
            if (error->site.source[0]) std::snprintf(source,sourceSize,"%s",error->site.source);
            if (error->site.trace[0]) std::snprintf(trace,traceSize,"%s",error->site.trace);
        }
    }
    return finish(L, op, status, base);
}
extern "C" void mx_getref(lua_State* L, int slot) { lua_getref(L, slot); }

// Keep throwing compiler calls inside C++ and publish the native buffer only
// after it is complete. The output allocator is injectable by the native probe.
template<typename AllocateOutput>
static int compileNative(const char* data, size_t length, int release, char** bytes, size_t* size,
    AllocateOutput allocateOutput) noexcept {
    *bytes = nullptr;
    *size = 0;
    if (!data && length) return 3;
    try {
        Luau::CompileOptions options{};
        options.optimizationLevel = release ? 2 : 1;
        options.debugLevel = release ? 1 : 2;
        const std::string result = Luau::compile(std::string(data ? data : "", length), options);
        if (result.empty()) return 3;

        auto* copy = static_cast<char*>(allocateOutput(result.size()));
        if (!copy) return 2;
        std::memcpy(copy, result.data(), result.size());
        *bytes = copy;
        *size = result.size();
        return result.front() == '\0' ? 1 : 0;
    } catch (const std::bad_alloc&) { return 2; }
      catch (...) { return 3; }
}

extern "C" int mx_compile(const char* data, size_t length, int release, char** bytes, size_t* size) noexcept {
    return compileNative(data,length,release,bytes,size,[](size_t count) { return std::malloc(count); });
}
extern "C" void mx_free(void* p) { std::free(p); }

extern "C" const char* mx_revision() { return MEYKO_LUAU_REVISION; }

extern "C" size_t mx_layout(unsigned index) {
    const size_t layout[] = {sizeof(Operation), alignof(Operation), offsetof(Operation,data),
        offsetof(Operation,size), offsetof(Operation,name), offsetof(Operation,context),
        offsetof(Operation,entry), offsetof(Operation,code), offsetof(Operation,slot),
        offsetof(Operation,category), offsetof(Operation,error), sizeof(lua_Number), sizeof(void*), LUA_VECTOR_SIZE,
        sizeof(LUA_VECTOR_TYPE), LUA_TNIL, LUA_TBOOLEAN, LUA_TNUMBER, LUA_TVECTOR,
        LUA_TSTRING, LUA_TTABLE, LUA_TFUNCTION, LUA_TUSERDATA, LUA_TTHREAD, LUA_TBUFFER,LUA_ERRMEM,LUA_USE_LONGJMP,
        size_t(OpCode::seal), size_t(OpCode::load), size_t(OpCode::pushString),
        size_t(OpCode::retain), size_t(OpCode::setGlobal), size_t(OpCode::getGlobal),
        size_t(OpCode::newTable), size_t(OpCode::rawGet), size_t(OpCode::rawSet),
        size_t(OpCode::newBuffer), size_t(OpCode::closure), size_t(OpCode::hostObject),
        size_t(OpCode::next), size_t(OpCode::collect), size_t(OpCode::scriptObject),
        size_t(OpCode::freeze), size_t(OpCode::copyValue), size_t(OpCode::threadError),
        size_t(OpCode::weakKeys), size_t(OpCode::tableMeta), size_t(OpCode::boundedCount), size_t(OpCode::retireThread)};
    return index < sizeof(layout)/sizeof(*layout) ? layout[index] : size_t(-1);
}

extern "C" int mx_object(lua_State* L,int index) {
    auto* wrapper = static_cast<Wrapper*>(lua_touserdatatagged(L,index,1));
    return wrapper && lua_objlen(L,index) == sizeof(Wrapper) ? wrapper->id : 0;
}

// The "s" query reads metadata only. It never requests a closure on the stack.
extern "C" const char* mx_caller(lua_State* L) {
    lua_Debug ar{};
    for (int level = 1; level < 256 && lua_getinfo(L,level,"s",&ar); ++level)
        if (ar.what[0] != 'C') return ar.source;
    return nullptr;
}
extern "C" size_t mx_current(lua_State* L) { return heap(L)->current; }
extern "C" size_t mx_peak(lua_State* L) { return heap(L)->peak; }


extern "C" int mx_copyvalue(lua_State* L,int index,int type,void* destination,size_t size) {
    auto* payload = static_cast<const char*>(lua_touserdatatagged(L,index,2));
    if (!payload || size_t(lua_objlen(L,index)) != sizeof(int)+size) return 0;
    int actual;
    memcpy(&actual,payload,sizeof(int));
    if (type != actual) return 0;
    if (destination) memcpy(destination,payload+sizeof(int),size);
    return 1;
}
