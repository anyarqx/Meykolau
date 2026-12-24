module meykolau.compiler;

import meykolau.native;
import std.utf : validate;

/// What kind of failure an error reports. Scripts see only its message.
enum Failure
{
    /// The source is not valid Luau.
    compilation,
    /// A script error or an operation in the wrong state.
    runtime,
    /// A value that does not match its declared type or range.
    argument,
    /// A configured limit, including memory.
    limit,
    /// A handle that was released, expired, or belongs to another VM or thread.
    invalidReference,
    /// A registration that is invalid or comes too late.
    configuration,
    /// The execution limit of a call.
    timeout,
    /// The cancellation of a task or of the whole VM.
    cancelled,
    /// A missing capability, or an effect inside a decision.
    permission,
    /// A module that cannot be found or initialized.
    moduleLoad,
    /// An asynchronous operation that its worker reported as failed.
    asyncOperation,
    /// An exception other than `LuauException` in a callback. See `VMOptions.nativeErrorSink`.
    nativeFailure
}

/// A bounded description of one failure.
struct Diagnostic
{
    Failure kind;
    string message;
    /// Logical name of the chunk, or of the module that failed to load.
    string source;
    /// Innermost frame first, one `source:line` per line.
    string trace;
    /// Zero outside a task.
    long taskId, contextId;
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
        // A compiler message names its source, also when a module fails to load because of it.
        if (source.length && message.startsWith(source)
                && message.length > source.length && message[source.length] == ':')
            return digits(message[source.length + 1 .. $]);
        return 0;
    }
}

/// The only exception type that the library throws for recoverable failures.
final class LuauException : Exception
{
    immutable Diagnostic diagnostic;
    /// Throw it from a callback to choose the message that the script receives.
    this(Failure kind, string message, string source = "", string trace = "")
    {
        diagnostic = immutable Diagnostic(kind, message, source, trace);
        super(message);
    }
}

/// Most checks run on every native call. Without the pragma each one is a call into this module.
package(meykolau) void require(bool ok, Failure kind, string message)
{
    pragma(inline, true);
    if (!ok)
        throw new LuauException(kind, message);
}

/// Largest integer magnitude that a Luau number represents without neighbors colliding.
package(meykolau) enum long safeInteger = (1L << double.mant_dig) - 1;

/// Options of `compile`.
struct CompileOptions
{
    /// Optimize more and keep less debug information.
    bool releaseProfile;
    size_t maxSourceBytes = 1024 * 1024;
}

/// Compiled bytecode together with its source. See `compile`.
final class Chunk
{
    private this()
    {
    }

    package(meykolau) immutable(char)[] bytes;
    private string label, original;
    private CompileOptions profile;

    /// The text that was compiled.
    @property string source() const
    {
        return original;
    }

    /// Size of the bytecode.
    @property size_t byteLength() const
    {
        return bytes.length;
    }

    /// The logical name used by diagnostics and relative imports.
    @property string sourceName() const
    {
        return label;
    }

    /// The options that produced this chunk.
    @property CompileOptions options() const
    {
        return profile;
    }

    /// Digest of the linked Luau source and bridge. Use it to key stored build results.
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

/// At most `limit` bytes of text, cut between characters.
package(meykolau) inout(char)[] clip(inout(char)[] text, size_t limit) @safe pure nothrow @nogc
{
    if (text.length <= limit)
        return text;
    foreach (_; 0 .. 3)
        if (limit && (text[limit] & 0xC0) == 0x80)
            --limit;
    return text[0 .. limit];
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

/// Source names are logical. One that looks like a host path would leak it to scripts.
private void checkSourceName(string name)
{
    import std.algorithm : any, canFind;

    require(name.length && name.length <= 200 && name[0] != '/'
            && !name.canFind("..") && !name.any!(c => c < 32 || c == ':'
                || c == '\\'), Failure.argument, "Expected logical source name");
    checkText(name);
}

/// Compile for any number of VMs. The result holds no VM state and is safe to share.
Chunk compile(string source, string sourceName, CompileOptions options = CompileOptions.init)
{
    import std.algorithm : min;

    require(source.length <= options.maxSourceBytes, Failure.limit, "Source exceeds byte limit");
    checkSourceName(sourceName);
    checkText(source);
    char* result;
    size_t count;
    auto status = mx_compile(source.ptr, source.length, options.releaseProfile, &result, &count);
    scope (exit)
        mx_free(result);
    final switch (status)
    {
    case CompileStatus.compiled:
        break;
    case CompileStatus.rejected:
        // A zero byte marks the text, which starts with the position.
        auto reason = count > 1
            ? diagnosticText(result[1 .. min(count, 1025)]) : ": Compilation failed";
        throw new LuauException(Failure.compilation, sourceName ~ reason, sourceName);
    case CompileStatus.outOfMemory:
        throw new LuauException(Failure.limit,
                "Compiler allocation failed", sourceName);
    case CompileStatus.failed:
        throw new Error("Unexpected native compiler failure");
    }
    auto chunk = new Chunk;
    chunk.bytes = result[0 .. count].idup;
    chunk.original = source;
    chunk.label = sourceName;
    chunk.profile = options;
    return chunk;
}
