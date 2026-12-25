#include "lua.h"
#include "lualib.h"
#include "Luau/Compiler.h"
#include <chrono>
#include <cstdio>
#include <string>

// Benchmark-only trusted input. Both paths use the same interpreter build
// and mutable import environment. The raw baseline omits wrapper validation.
static int increment(lua_State* L) {
    lua_pushnumber(L, lua_tonumber(L, 1) + 1);
    return 1;
}

static void sample(const char* name, int count, std::chrono::steady_clock::time_point start) {
    auto ns = std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - start);
    std::printf("%s,%d,%lld\n", name, count, static_cast<long long>(ns.count()));
}

int main() {
    auto L = luaL_newstate();
    if (!L) return 1;
    lua_pushcfunction(L, increment, "add");
    lua_setglobal(L, "add");
    lua_setsafeenv(L, LUA_GLOBALSINDEX, false);
    constexpr char source[] =
        "return function(n) local v=0 for i=1,n do v=add(v) end return v end, function(x) return x end";
    {
        Luau::CompileOptions options{};
        options.optimizationLevel = 2;
        options.debugLevel = 1;
        const std::string bytes = Luau::compile(std::string(source, sizeof(source) - 1), options);

        if (bytes.empty() || bytes.front() == '\0' || luau_load(L, "direct", bytes.data(), bytes.size(), 0)) {
            lua_close(L);
            return 1;
        }
    }

    if (lua_pcall(L, 0, 2, 0)) {
        lua_close(L);
        return 1;
    }

    for (int i = 0; i < 6; ++i) {
        lua_pushvalue(L, 1);
        lua_pushnumber(L, 100000);
        auto begin = std::chrono::steady_clock::now();
        if (lua_pcall(L, 1, 1, 0) || lua_tonumber(L, -1) != 100000) return 1;
        if (i) sample("direct-native", 100000, begin);
        lua_pop(L, 1);
        begin = std::chrono::steady_clock::now();

        for (int j = 0; j < 10000; ++j) {
            lua_pushvalue(L, 2);
            lua_pushnumber(L, j);
            if (lua_pcall(L, 1, 1, 0) || lua_tonumber(L, -1) != j) return 1;
            lua_pop(L, 1);
        }

        if (i) sample("direct-script", 10000, begin);
    }
    lua_close(L);
}
