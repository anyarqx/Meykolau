import meykolau;
import core.time : MonoTime, msecs;
import std.algorithm : startsWith;
import std.exception : enforce;
import std.path : baseName, buildPath, dirName;
import std.stdio : writeln, stderr, write;

enum usage = q"HELP
meykolau run ENTRY.luau --root DIRECTORY
meykolau test --root DIRECTORY
meykolau check ENTRY.luau --root DIRECTORY
meykolau dump-api [--format text|json|definitions]

Test runs every test_*.luau entry in its own Runtime.
Check uses LUAU_LSP or luau-lsp on PATH with the Runtime's definitions.
HELP";

private int runEntry(Project project, string entry)
{
    RuntimeOptions options;
    options.wake = new WakeSignal;
    options.vm.logSink = line => writeln(line);
    // The developer owns this terminal and must not lose output to a server's quota.
    with (options.vm.limits)
        logMessagesPerSecond = logBytesPerSecond = logMessageBytes = uint.max;
    bool failed;
    options.errorSink = (Diagnostic d) {
        failed = true;
        stderr.writeln(d.message);
        if (d.trace.length)
            stderr.writeln(d.trace);
    };
    auto runtime = new Runtime(options);
    scope (exit)
        runtime.close();
    runtime.addProject(project);
    auto task = runtime.start(project.entry(entry), "@project/" ~ entry);
    auto start = MonoTime.currTime;
    while (true)
    {
        auto elapsed = MonoTime.currTime - start;
        enforce(elapsed.total!"seconds" < 30, "CLI execution timeout");
        auto report = runtime.step(elapsed.total!"usecs" / 1e6, 256);
        if (!report.pending)
            break;
        if (!runtime.hasImmediateWork)
        {
            import std.algorithm : min;

            auto until = min(30.0, report.nextWake.get(30.0));
            auto left = until * 1000 - (MonoTime.currTime - start).total!"msecs";
            if (left > 0)
                options.wake.wait((cast(long) left).msecs);
        }
    }
    return failed || task.status != TaskStatus.completed ? 1 : 0;
}

private int checkEntry(Project project, string entry)
{
    import std.file : tempDir, mkdir, mkdirRecurse, rmdirRecurse, write, thisExePath;
    import std.uuid : randomUUID;
    import std.process : spawnProcess, wait, environment;

    // Only validated module names are used as destinations in this private projection.
    auto runtime = new Runtime;
    scope (exit)
        runtime.close();
    runtime.addProject(project);
    project.entry(entry);
    auto projection = buildPath(tempDir(), "meyko-check-" ~ randomUUID().toString());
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
    ]));
}

int main(string[] args)
{
    try
    {
        if (args.length == 2 && args[1] == "--help")
        {
            write(usage);
            return 0;
        }
        enforce(args.length >= 2, usage);
        switch (args[1])
        {
        case "run":
        case "check":
            enforce(args.length == 5 && args[3] == "--root", usage);
            auto project = snapshotProject(args[4]);
            return args[1] == "run" ? runEntry(project, args[2]) : checkEntry(project, args[2]);
        case "test":
            enforce(args.length == 4 && args[2] == "--root", usage);
            auto project = snapshotProject(args[3]);
            uint count, failures;
            foreach (entry; project.paths)
                if (baseName(entry).startsWith("test_"))
                {
                    ++count;
                    immutable failed = runEntry(project, entry) != 0;
                    failures += failed;
                    writeln(failed ? "FAIL " : "ok   ", entry);
                }
            enforce(count, "No test_*.luau entries found");
            writeln(count, " test entries, ", failures, " failed");
            return failures ? 1 : 0;
        case "dump-api":
            enforce(args.length == 2 || (args.length == 4 && args[2] == "--format"), usage);
            auto runtime = new Runtime;
            scope (exit)
                runtime.close();
            switch (args.length == 2 ? "text" : args[3])
            {
            case "text":
                write(runtime.vm.reference);
                break;
            case "json":
                write(runtime.vm.dumpApi);
                break;
            case "definitions":
                write(runtime.vm.definitions);
                break;
            default:
                throw new Exception(usage);
            }
            return 0;
        default:
            throw new Exception(usage);
        }
    }
    catch (Exception ex)
    {
        stderr.writeln(ex.msg);
        return 1;
    }
}
