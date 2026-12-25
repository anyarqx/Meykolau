// Compile the actual internal allocator in an isolated test executable. This
// target does not link meyko_bridge or publish its test access in the ABI.
#include "../native/bridge.cpp"

// The test executable alone controls allocations made by the real compiler.
static bool failNew;
void* operator new(std::size_t size) {
    if (failNew) {
        failNew = false;
        throw std::bad_alloc();
    }
    if (void* p = std::malloc(size ? size : 1)) return p;
    throw std::bad_alloc();
}
void* operator new(std::size_t size, const std::nothrow_t&) noexcept {
    try {
        return ::operator new(size);
    } catch (const std::bad_alloc&) { return nullptr; }
}
void operator delete(void* p, const std::nothrow_t&) noexcept { std::free(p); }
void operator delete(void* p) noexcept { std::free(p); }
void operator delete(void* p, std::size_t) noexcept { std::free(p); }

static void stage(const char* message) {
    std::fprintf(stderr, "allocator_test: %s\n", message);
    std::fflush(stderr);
}

static bool expectCompilation(const char* source, size_t length, int release, CompileStatus expected) {
    char* bytes = nullptr;
    size_t size = 0;
    const CompileStatus status = mx_compile(source, length, release, &bytes, &size);
    const bool passed = status == expected && bytes && size > (expected == rejected ? 1u : 0u) &&
                        (bytes[0] == '\0') == (expected == rejected);
    mx_free(bytes);
    return passed;
}

static int testCompiler(int release) {
    constexpr char source[] = "local function f(a,b) return a+b end return f(1,2)";
    constexpr char invalid[] = "local =";
    stage(release ? "compiler release" : "compiler development");

    stage("valid source and diagnostic");
    if (!expectCompilation(source, sizeof(source) - 1, release, compiled)) return 12;
    if (!expectCompilation(invalid, sizeof(invalid) - 1, release, rejected)) return 15;
    if (!expectCompilation(nullptr, 0, release, compiled)) return 17;

    char sentinel = 0;
    char* bytes = &sentinel;
    size_t size = 1;
    stage("output allocation failure");
    for (bool diagnostic : {false, true}) {
        bool attempted = false;
        bytes = &sentinel;
        size = 1;
        const CompileStatus status = compileNative(diagnostic ? invalid : source,
                                                   diagnostic ? sizeof(invalid) - 1 : sizeof(source) - 1,
                                                   release, &bytes, &size, [&](size_t count) -> void* {
                                                       attempted = count != 0;
                                                       return nullptr;
                                                   });
        if (status != exhausted || bytes || size || !attempted) return 13;
    }

    // Empty input reaches the compiler's own early allocation on the supported
    // standard libraries without a heap allocation for the source string.
    for (bool empty : {false, true}) {
        stage(empty ? "C++ allocation failure (empty source)" : "C++ allocation failure (nonempty source)");
        bytes = &sentinel;
        size = 1;
        failNew = true;
        const CompileStatus status =
            mx_compile(empty ? nullptr : source, empty ? 0 : sizeof(source) - 1, release, &bytes, &size);
        if (status != exhausted || bytes || size || failNew) return 14;
    }

    stage("unexpected C++ exception");
    struct UnexpectedFailure {};
    bytes = &sentinel;
    size = 1;
    if (compileNative(source, sizeof(source) - 1, release, &bytes, &size,
                      [](size_t) -> void* { throw UnexpectedFailure{}; }) != failed ||
        bytes || size)
        return 18;

    stage("invalid source pointer");
    bytes = &sentinel;
    size = 1;
    if (mx_compile(nullptr, 1, release, &bytes, &size) != failed || bytes || size) return 19;

    stage("compiler recovery");
    if (!expectCompilation(source, sizeof(source) - 1, release, compiled)) return 16;
    if (!expectCompilation(invalid, sizeof(invalid) - 1, release, rejected)) return 16;
    return 0;
}

/// Checks that pass before one tells that the time is over.
static int passing(Heap& h) {
    int count = 0;
    while (count < 1000 && !stopping(&h)) ++count;
    return count;
}

// The clock is read for one check in sixteen, and more often when little time is left.
static int testDeadline() {
    using std::chrono::milliseconds;
    using std::chrono::steady_clock;
    static Token requested{tokenRequested};
    stage("deadline");
    if (checksUntilReading(1'000'000'000) != 15 || checksUntilReading(4'500'000) != 4) return 20;
    if (checksUntilReading(900'000) != 0 || checksUntilReading(-1'000'000'000) != 0) return 21;

    Heap h{};
    h.principal = h.task = &neverRequested;
    h.deadline = steady_clock::now() + std::chrono::hours(1);
    if (stopping(&h) || h.unread != 15 || passing(h) != 1000) return 22;
    // Time runs out between two readings.
    h.unread = 15;
    h.deadline = steady_clock::now() - milliseconds(1);
    if (passing(h) != 15) return 23;
    // From then on no check passes, whatever the clock or the count say.
    h.unread = 15;
    h.deadline = steady_clock::now() + std::chrono::hours(1);
    if (passing(h) != 0) return 24;

    // Close to the end every check reads the clock.
    h.expired = false;
    h.unread = 0;
    h.deadline = steady_clock::now() + std::chrono::microseconds(900);
    if (!stopping(&h) && h.unread != 0) return 25;

    // A cancellation waits for no reading.
    h.expired = false;
    h.unread = 15;
    h.deadline = steady_clock::now() + std::chrono::hours(1);
    h.task = &requested;
    if (passing(h) != 0 || h.unread != 15) return 29;
    return 0;
}

int main() {
    for (int release = 0; release <= 1; ++release)
        if (int status = testCompiler(release)) return status;

    if (int status = testDeadline()) return status;

    stage("VM allocator accounting");
    Heap h{};
    h.limit = 128;
    if (allocate(&h, nullptr, 0, 0) || h.current) return 1;
    auto* bytes = static_cast<unsigned char*>(allocate(&h, nullptr, 0, 32));
    if (!bytes || h.current != 32 || h.peak != 32) return 2;
    bytes[0] = 42;
    h.failAt = h.attempts + 1;
    if (allocate(&h, bytes, 32, 96) || bytes[0] != 42 || h.current != 32) return 3;
    if (allocate(&h, bytes, 32, std::numeric_limits<size_t>::max()) || h.current != 32) return 4;
    bytes = static_cast<unsigned char*>(allocate(&h, bytes, 32, 96));
    if (!bytes || bytes[0] != 42 || h.current != 96 || h.peak != 96) return 5;
    h.failAt = h.attempts + 1;
    if (allocate(&h, bytes, 96, 96) != bytes) return 8;
    bytes = static_cast<unsigned char*>(allocate(&h, bytes, 96, 16));
    if (!bytes || h.current != 16 || h.peak != 96 || bytes[0] != 42) return 6;
    if (allocate(&h, bytes, 16, 0) || h.current != 0) return 7;
    stage("permission to pass the limit");
    h.failAt = 0;
    h.refused = false;
    auto* held = allocate(&h, nullptr, 0, 100);
    if (!held || h.refused || allocate(&h, nullptr, 0, 64) || !h.refused) return 26;
    void* extra;
    {
        Shrinking permission(&h);
        extra = allocate(&h, nullptr, 0, 64);
    }
    // The heap is above its limit now, and what is left must not wrap around.
    if (!extra || h.current != 164 || h.shrinking || allocate(&h, nullptr, 0, 1)) return 27;
    allocate(&h, held, 100, 0);
    allocate(&h, extra, 64, 0);
    if (h.current != 0) return 28;
    stage("VM bootstrap and close");
    auto* vm = mx_open(4 << 20, 0);
    if (!vm) return 9;
    if (lua_encodepointer(vm, 1) == 1 && lua_encodepointer(vm, 2) == 2) return 11;
    size_t last = mx_attempts(vm);
    mx_close(vm);

    for (size_t i = 1; i <= last + 1; ++i) {
        std::fprintf(stderr, "allocator_test: VM bootstrap allocation %zu/%zu\n", i, last + 1);
        std::fflush(stderr);
        vm = mx_open(4 << 20, i);
        if (vm) mx_close(vm);
        if (i == last + 1 && !vm) return 10;
    }

    stage("passed");
    return 0;
}
