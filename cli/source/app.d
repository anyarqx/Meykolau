import meykolau;
import core.thread : Thread;
import core.time : Duration, MonoTime, seconds;
import std.algorithm : canFind, max, min, startsWith;
import std.conv : ConvException, to;
import std.exception : enforce, ifThrown;
import std.path : baseName, buildPath, dirName;
import std.stdio : writeln, stderr, write;

enum usage = q"HELP
meykolau run ENTRY.luau --root DIRECTORY
meykolau test --root DIRECTORY [--limit SECONDS]
meykolau check ENTRY.luau --root DIRECTORY
meykolau dump-api [--format markdown|json|definitions]

Test runs every test_*.luau entry in its own Runtime. Its clock is simulated and
jumps to the next timer, so waiting takes no time. The limit is real time for
each test, 30 seconds by default.
Check uses LUAU_LSP or luau-lsp on PATH with the Runtime's definitions.
HELP";

/// A runtime that prints what the scripts of a developer print and what fails.
private final class Session
{
    Runtime runtime;
    Task task;
    bool failed;

    this(Project project, string entry)
    {
        RuntimeOptions options;
        options.vm.logSink = line => writeln(line);

        // The developer owns this terminal and must not lose output to a server's quota.
        with (options.vm.limits)
            logMessagesPerSecond = logBytesPerSecond = logMessageBytes = uint.max;
        options.errorSink = (Diagnostic d) {
            failed = true;
            stderr.writeln(d.message);
            if (d.trace.length)
                stderr.writeln(d.trace);
        };

        runtime = new Runtime(options);
        scope (failure)
            runtime.close();
        runtime.addProject(project);
        task = runtime.context.start(project.entry(entry), "@project/" ~ entry);
    }

    bool passed()
    {
        return !failed && task.status == TaskStatus.completed;
    }
}

private bool runEntry(Project project, string entry)
{
    auto session = new Session(project, entry);
    auto runtime = session.runtime;
    scope (exit)
        runtime.close();
    immutable start = MonoTime.currTime;
    double elapsed()
    {
        return (MonoTime.currTime - start).total!"usecs" / 1e6;
    }

    while (true)
    {
        auto report = runtime.step(elapsed, 256);
        if (!report.pending)
            return session.passed;
        immutable pause = runtime.pause(elapsed);
        enforce(pause != Duration.max, "The script " ~ endlessWait(report));
        Thread.sleep(pause);
    }
}

/// The command line gives scripts no function that answers later, so only a timer can wake a task.
private string endlessWait(const StepResult report)
{
    return "waits forever: no timer is left and nothing else can wake " ~ (report.pending == 1
            ? "its last task" : "its " ~ report.pending.to!string ~ " tasks");
}

/// Run a test on a simulated clock, which jumps to the next timer. A long wait takes no time, and a
/// wait that nothing can end is a failure. `limit` is real time.
private bool testEntry(Project project, string entry, Duration limit)
{
    auto session = new Session(project, entry);
    auto runtime = session.runtime;
    scope (exit)
        runtime.close();
    immutable end = MonoTime.currTime + limit;
    double now = 0;

    while (true)
    {
        auto report = runtime.step(now, StepBudget(256, min(limit, 1.seconds), limit));
        if (!report.pending)
            return session.passed;
        enforce(MonoTime.currTime < end, "The test ran longer than " ~ limit.toString);
        if (runtime.hasImmediateWork)
            continue;
        enforce(!report.nextWake.isNull, "The test " ~ endlessWait(report));
        now = max(now, report.nextWake.get);
    }
}

private bool testProject(Project project, Duration limit)
{
    uint count, failures;
    foreach (entry; project.paths)
    {
        if (!baseName(entry).startsWith("test_"))
            continue;

        ++count;
        bool passed;
        try
            passed = testEntry(project, entry, limit);
        catch (Exception failure)
            stderr.writeln(failure.msg);
        failures += !passed;
        writeln(passed ? "ok   " : "FAIL ", entry);
    }

    enforce(count, "No test_*.luau entries found");
    writeln(count, " test entries, ", failures, " failed");
    return !failures;
}

private void dumpApi(string format)
{
    auto runtime = new Runtime;
    scope (exit)
        runtime.close();

    switch (format)
    {
    case "markdown":
        write(runtime.vm.api.markdown);
        break;
    case "json":
        write(runtime.vm.api.json);
        break;
    case "definitions":
        write(runtime.vm.api.definitions);
        break;
    default:
        throw new UsageError("Unknown format: " ~ format);
    }
}

private bool checkEntry(Project project, string entry)
{
    import std.file : tempDir, mkdir, mkdirRecurse, rmdirRecurse, write;
    import std.uuid : randomUUID;
    import std.process : spawnProcess, wait, environment;

    // Only validated module names are used as destinations in this private projection.
    auto runtime = new Runtime;
    scope (exit)
        runtime.close();
    runtime.addProject(project);
    project.entry(entry);
    auto projection = buildPath(tempDir(), "meykolau-check-" ~ randomUUID().toString());
    mkdir(projection);
    scope (exit)
        rmdirRecurse(projection);

    foreach (path, source; runtime.analysisFiles())
    {
        auto destination = buildPath(projection, path);
        mkdirRecurse(dirName(destination));
        write(destination, source);
    }

    auto definitions = buildPath(projection, "api.d.luau");
    auto sources = buildPath(projection, "project");
    version (Windows)
        enum binary = "luau-lsp.exe";
    else
        enum binary = "luau-lsp";
    auto lsp = environment.get("LUAU_LSP", binary);
    return wait(spawnProcess([
        lsp, "analyze", "--platform=standard", "--flag:LuauSolverV2=true",
        "--definitions=@host=" ~ definitions, buildPath(sources, entry)
    ])) == 0;
}

/// A mistake in the command line. The help follows its message.
private final class UsageError : Exception
{
    this(string message, string file = __FILE__, size_t line = __LINE__)
    {
        super(message, file, line);
    }
}

/// What the command line asks for.
private struct Request
{
    string command, entry, root;
    string format = "markdown";
    Duration limit = 30.seconds;
}

private Request parse(string[] args)
{
    enforce!UsageError(args.length, "Missing command");
    Request request;
    request.command = args[0];
    string[] options = optionsOf(request.command);
    immutable takesEntry = request.command == "run" || request.command == "check";

    for (size_t at = 1; at < args.length; ++at)
    {
        string word = args[at];
        if (!word.startsWith("-"))
        {
            enforce!UsageError(takesEntry && !request.entry.length, "Unexpected argument: " ~ word);
            request.entry = word;
            continue;
        }

        enforce!UsageError(options.canFind(word), "Unknown option: " ~ word);
        enforce!UsageError(at + 1 < args.length && !args[at + 1].startsWith("--"),
                "Missing value after " ~ word);
        setOption(request, word, args[++at]);
    }

    enforce!UsageError(!takesEntry || request.entry.length, "Missing ENTRY.luau");
    enforce!UsageError(!options.canFind("--root") || request.root.length,
            "Missing --root DIRECTORY");
    return request;
}

private string[] optionsOf(string command)
{
    switch (command)
    {
    case "run":
    case "check":
        return ["--root"];
    case "test":
        return ["--root", "--limit"];
    case "dump-api":
        return ["--format"];
    default:
        throw new UsageError("Unknown command: " ~ command);
    }
}

private void setOption(ref Request request, string option, string value)
{
    final switch (option)
    {
    case "--root":
        request.root = value;
        break;
    case "--format":
        request.format = value;
        break;
    case "--limit":
        request.limit = ifThrown!ConvException(value.to!uint, 0).seconds;
        enforce!UsageError(request.limit > Duration.zero,
                "Expected a positive number of seconds after --limit: " ~ value);
        break;
    }
}

private bool execute(Request request)
{
    switch (request.command)
    {
    case "run":
        return runEntry(snapshotProject(request.root), request.entry);
    case "check":
        return checkEntry(snapshotProject(request.root), request.entry);
    case "test":
        return testProject(snapshotProject(request.root).compile, request.limit);
    default:
        dumpApi(request.format);
        return true;
    }
}

int main(string[] args)
{
    if (args.length == 2 && args[1] == "--help")
    {
        write(usage);
        return 0;
    }

    try
        return execute(parse(args[1 .. $])) ? 0 : 1;
    catch (UsageError mistake)
        stderr.write(mistake.msg, "\n\n", usage);
    catch (Exception failure)
        stderr.writeln(failure.msg);
    return 1;
}
