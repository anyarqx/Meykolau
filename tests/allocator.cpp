// Compile the actual internal allocator in an isolated test executable. This
// target does not link meyko_bridge or publish its test access in the ABI.
#include "../native/bridge.cpp"

// The test executable alone controls allocations made by the real compiler.
static bool failNew;
void* operator new(std::size_t size) {
    if (failNew) { failNew = false; throw std::bad_alloc(); }
    if (void* p = std::malloc(size ? size : 1)) return p;
    throw std::bad_alloc();
}
void* operator new(std::size_t size, const std::nothrow_t&) noexcept {
    try { return ::operator new(size); } catch (const std::bad_alloc&) { return nullptr; }
}
void operator delete(void* p, const std::nothrow_t&) noexcept { std::free(p); }
void operator delete(void* p) noexcept { std::free(p); }
void operator delete(void* p, std::size_t) noexcept { std::free(p); }

static void stage(const char* message) {
    std::fprintf(stderr,"allocator_test: %s\n",message);
    std::fflush(stderr);
}

static bool expectCompilation(const char* source, size_t length, int release, int expected) {
    char* bytes = nullptr;
    size_t size = 0;
    const int status = mx_compile(source,length,release,&bytes,&size);
    const bool passed = status == expected && bytes && size > (expected == 1 ? 1u : 0u)
        && (bytes[0] == '\0') == (expected == 1);
    mx_free(bytes);
    return passed;
}

static int testCompiler(int release) {
    constexpr char source[] = "local function f(a,b) return a+b end return f(1,2)";
    constexpr char invalid[] = "local =";
    stage(release ? "compiler release" : "compiler development");

    stage("valid source and diagnostic");
    if (!expectCompilation(source,sizeof(source)-1,release,0)) return 12;
    if (!expectCompilation(invalid,sizeof(invalid)-1,release,1)) return 15;
    if (!expectCompilation(nullptr,0,release,0)) return 17;

    char sentinel = 0;
    char* bytes = &sentinel;
    size_t size = 1;
    stage("output allocation failure");
    for (bool diagnostic : {false,true}) {
        bool attempted = false;
        bytes = &sentinel;
        size = 1;
        const int status = compileNative(diagnostic ? invalid : source,
            diagnostic ? sizeof(invalid)-1 : sizeof(source)-1,release,&bytes,&size,
            [&](size_t count) -> void* {
                attempted = count != 0;
                return nullptr;
            });
        if (status != 2 || bytes || size || !attempted) return 13;
    }

    // Empty input reaches the compiler's own early allocation on the supported
    // standard libraries without a heap allocation for the source string.
    for (bool empty : {false,true}) {
        stage(empty ? "C++ allocation failure (empty source)" : "C++ allocation failure (nonempty source)");
        bytes = &sentinel;
        size = 1;
        failNew = true;
        const int status = mx_compile(empty ? nullptr : source,empty ? 0 : sizeof(source)-1,release,&bytes,&size);
        if (status != 2 || bytes || size || failNew) return 14;
    }

    stage("unexpected C++ exception");
    struct UnexpectedFailure {};
    bytes = &sentinel;
    size = 1;
    if (compileNative(source,sizeof(source)-1,release,&bytes,&size,
            [](size_t) -> void* { throw UnexpectedFailure{}; }) != 3 || bytes || size) return 18;

    stage("invalid source pointer");
    bytes = &sentinel;
    size = 1;
    if (mx_compile(nullptr,1,release,&bytes,&size) != 3 || bytes || size) return 19;

    stage("compiler recovery");
    if (!expectCompilation(source,sizeof(source)-1,release,0)) return 16;
    if (!expectCompilation(invalid,sizeof(invalid)-1,release,1)) return 16;
    return 0;
}

int main() {
    for (int release = 0; release <= 1; ++release)
        if (int status = testCompiler(release)) return status;

    stage("VM allocator accounting");
    Heap h{};
    h.limit = 128;
    if (allocate(&h,nullptr,0,0) || h.current) return 1;
    auto* bytes = static_cast<unsigned char*>(allocate(&h,nullptr,0,32));
    if (!bytes || h.current != 32 || h.peak != 32) return 2;
    bytes[0] = 42;
    h.failAt = h.attempts + 1;
    if (allocate(&h,bytes,32,96) || bytes[0] != 42 || h.current != 32) return 3;
    if (allocate(&h,bytes,32,std::numeric_limits<size_t>::max()) || h.current != 32) return 4;
    bytes = static_cast<unsigned char*>(allocate(&h,bytes,32,96));
    if (!bytes || bytes[0] != 42 || h.current != 96 || h.peak != 96) return 5;
    h.failAt = h.attempts+1;
    if (allocate(&h,bytes,96,96) != bytes) return 8;
    bytes = static_cast<unsigned char*>(allocate(&h,bytes,96,16));
    if (!bytes || h.current != 16 || h.peak != 96 || bytes[0] != 42) return 6;
    if (allocate(&h,bytes,16,0) || h.current != 0) return 7;
    stage("VM bootstrap and close");
    auto* vm = mx_open(4 << 20,0);
    if (!vm) return 9;
    if (lua_encodepointer(vm, 1) == 1 && lua_encodepointer(vm, 2) == 2) return 11;
    size_t last = mx_attempts(vm);
    mx_close(vm);
    for (size_t i=1; i <= last+1; ++i) {
        std::fprintf(stderr,"allocator_test: VM bootstrap allocation %zu/%zu\n",i,last+1);
        std::fflush(stderr);
        vm = mx_open(4 << 20,i);
        if (vm) mx_close(vm);
        if (i == last+1 && !vm) return 10;
    }
    stage("passed");
    return 0;
}
