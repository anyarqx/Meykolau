module meykolau.compiler;

import meykolau.native;
import std.utf : validate;

enum Failure
{
    compilation,
    runtime,
    argument,
    limit,
    invalidReference,
    configuration,
    timeout,
    cancelled,
    permission,
    moduleLoad,
    asyncOperation,
    nativeFailure
}

struct Diagnostic
{
    Failure kind;
    string message;
    string source;
    string trace;
    int taskId, contextId;
    /// One-based source line. Zero means the compiler or VM supplied no location.
    @property uint line() const
    {
        import std.string : lineSplitter, startsWith;

        static uint digits(string text)
        {
            uint value;
            foreach (c; text)
            {
                if (c < '0' || c > '9')
                    break;
                if (value > (uint.max - 9) / 10)
                    return 0;
                value = value * 10 + c - '0';
            }
            return value;
        }

        foreach (frame; trace.lineSplitter)
            if (frame.startsWith(source) && frame.length > source.length
                    && frame[source.length] == ':')
                return digits(frame[source.length + 1 .. $]);
        if (kind == Failure.compilation && message.startsWith(":"))
            return digits(message[1 .. $]);
        return 0;
    }
}

final class LuauException : Exception
{
    immutable Diagnostic diagnostic;
    this(Failure kind, string message, string source = "", string trace = "")
    {
        diagnostic = immutable Diagnostic(kind, message, source, trace);
        super(message);
    }
}

struct CompileOptions
{
    bool releaseProfile;
    size_t maxSourceBytes = 1024 * 1024;
}

final class Chunk
{
    private this()
    {
    }

    package(meykolau) immutable(char)[] bytes;
    private string label, original;
    @property string source() const
    {
        return original;
    }

    @property size_t byteLength() const
    {
        return bytes.length;
    }

    private CompileOptions profile;
    @property string sourceName() const
    {
        return label;
    }

    @property CompileOptions options() const
    {
        return profile;
    }

    static string buildIdentity()
    {
        import std.string : fromStringz;

        return fromStringz(mx_revision()).idup;
    }
}

package(meykolau) string diagnosticText(const(char)[] bytes)
{
    // Foreign errors may contain arbitrary bytes or end halfway through a scalar.
    import std.utf : byDchar, byChar;
    import std.array : array;

    return bytes.byDchar.byChar.array.idup;
}

package(meykolau) void checkText(string text)
{
    try
    {
        validate(text);
    }
    catch (Exception)
    {
        throw new LuauException(Failure.argument, "Invalid UTF-8");
    }
}

Chunk compile(string source, string sourceName, CompileOptions options = CompileOptions.init)
{
    import std.algorithm : canFind, min;

    if (source.length > options.maxSourceBytes)
        throw new LuauException(Failure.limit, "Source exceeds byte limit");
    if (!sourceName.length || sourceName.length > 200 || sourceName.canFind('\0'))
        throw new LuauException(Failure.argument, "Invalid source name");
    if (sourceName[0] == '/' || sourceName.canFind('\\')
            || sourceName.canFind(':') || sourceName.canFind(".."))
        throw new LuauException(Failure.argument, "Expected logical source name");
    foreach (c; sourceName)
        if (c < 32)
            throw new LuauException(Failure.argument, "Invalid source name");
    checkText(sourceName);
    checkText(source);
    char* result;
    size_t count;
    auto status = mx_compile(source.ptr, source.length, options.releaseProfile, &result, &count);
    scope (exit)
        mx_free(result);
    if (status == 2)
        throw new LuauException(Failure.limit, "Compiler allocation failed", sourceName);
    if (status == 3)
        throw new Error("Unexpected native compiler failure");
    if (status)
        throw new LuauException(Failure.compilation, count > 1
                ? diagnosticText(result[1 .. min(count, 1025)]) : "Compilation failed", sourceName);
    auto chunk = new Chunk;
    chunk.bytes = result[0 .. count].idup;
    chunk.original = source;
    chunk.label = sourceName;
    chunk.profile = options;
    return chunk;
}
