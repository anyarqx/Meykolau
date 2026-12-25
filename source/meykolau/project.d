module meykolau.project;

import meykolau.compiler;
import meykolau.modules : ModuleLimits;
import std.algorithm : canFind, endsWith;

/// A finite set of Luau sources held in memory. See `snapshotProject`.
struct Project
{
    private string[string] sources;
    private Chunk[string] chunks;

    /// Canonical source names relative to the authorized root.
    @property string[] paths() const
    {
        import std.algorithm : sort;

        return sources.keys.sort.release;
    }

    /// The text of one source.
    string entry(string relative) const
    {
        if (auto source = relative in sources)
            return *source;
        throw new LuauException(Failure.runtime, "Project source not found: " ~ relative);
    }

    /// The same project with the bytecode of every source. Any number of runtimes, in any thread, can
    /// add it without compiling again. If sources do not compile, one exception lists all of them, a
    /// line for each, in the order of `paths`. It needs no VM.
    Project compile(CompileOptions options = CompileOptions.init) const
    {
        import std.array : join;

        Project compiled;
        string[] errors;
        string first;
        foreach (path; paths)
        {
            immutable name = "@project/" ~ path;
            try
                compiled.chunks[path] = .compile(sources[path], name, options);
            catch (LuauException failure)
            {
                if (failure.diagnostic.kind != Failure.compilation)
                    throw failure;
                if (!errors.length)
                    first = name;
                errors ~= failure.msg;
            }
            compiled.sources[path] = sources[path];
        }

        if (errors.length)
            throw new LuauException(Failure.compilation, errors.join("\n"), null, first);
        return compiled;
    }

    package(meykolau) void each(scope void delegate(string, string, Chunk) visit)
    {
        foreach (path, text; sources)
            visit("@project/" ~ path, text, chunks.get(path, null));
    }
}

/// Refuse an entry of the project and name it. A path can hold any byte.
private void check(bool ok, string reason, string path)
{
    demand(ok, Failure.runtime, reason ~ ": " ~ (path.length ? diagnosticText(path) : "."));
}

/// Admission shared by every platform. Only the way to read an entry differs.
private struct Snapshot
{
    Project project;
    private ModuleLimits limits;
    private size_t entries, totalBytes;

    void visit(string path, uint depth)
    {
        check(depth < 32, "Directory depth limit", path);
        check(++entries <= entryLimit(limits.count), "Project entry limit", path);
    }

    /// Names that no module can have. A tool can keep any number of files there.
    static bool hidden(string name)
    {
        return name[0] == '.';
    }

    static bool selects(string path)
    {
        return path.endsWith(".luau") && !path.endsWith(".d.luau");
    }

    /// Admit a source and return the storage that must be filled before `add`.
    char[] reserve(string path, ulong size)
    {
        check(project.sources.length < limits.count
                && size <= limits.totalBytes - totalBytes, "Project source limit", path);
        totalBytes += cast(size_t) size;
        return new char[cast(size_t) size];
    }

    void add(string path, char[] text)
    {
        import std.exception : assumeUnique;

        project.sources[path] = assumeUnique(text);
    }
}

private size_t entryLimit(size_t modules) @safe pure nothrow @nogc
{
    return modules > (size_t.max - 32) / 8 ? size_t.max : modules * 8 + 32;
}

version (linux)
{
    import core.sys.posix.dirent : DIR;

    private extern (C) DIR* fdopendir(int);
}

/// Capture a finite source tree using directory-relative file descriptors.
/// The supplied root is a host-authorized directory. Each child open rejects symlinks.
version (linux) Project snapshotProject(string directory, ModuleLimits limits = ModuleLimits.init)
{
    import core.sys.posix.dirent : closedir, readdir;
    import core.sys.posix.fcntl : open, openat, AT_SYMLINK_NOFOLLOW, O_CLOEXEC,
        O_NOFOLLOW, O_RDONLY, O_DIRECTORY, O_NONBLOCK;
    import core.sys.posix.sys.stat : stat_t, fstat, fstatat, S_ISDIR, S_ISREG, S_ISLNK;
    import core.sys.posix.unistd : close, read, dup;
    import core.stdc.errno : errno;
    import std.string : toStringz, fromStringz;

    require(directory.length && !directory.canFind('\0'), Failure.runtime, "Invalid project root");
    enum flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK;
    while (directory.length > 1 && directory[$ - 1] == '/')
        directory = directory[0 .. $ - 1];

    auto root = open(directory.toStringz, flags | O_DIRECTORY);
    require(root >= 0, Failure.runtime, "Cannot open authorized project root");
    scope (exit)
        close(root);
    auto snapshot = Snapshot(Project.init, limits);

    void readSource(int file, string path, ulong size)
    {
        // A negative size becomes larger than every limit.
        auto data = snapshot.reserve(path, size);
        size_t offset;
        while (offset < data.length)
        {
            auto n = read(file, data.ptr + offset, data.length - offset);
            check(n > 0, "Project file changed during snapshot", path);
            offset += n;
        }

        char extra;
        check(read(file, &extra, 1) == 0, "Project file changed during snapshot", path);
        snapshot.add(path, data);
    }

    void walk(int parent, string prefix, uint depth)
    {
        auto copy = dup(parent);
        check(copy >= 0, "Cannot duplicate directory handle", prefix);
        auto dir = fdopendir(copy);
        if (!dir)
            close(copy);
        check(dir !is null, "Cannot enumerate project", prefix);
        scope (exit)
            closedir(dir);

        while (true)
        {
            errno = 0;
            auto ent = readdir(dir);

            if (ent is null)
            {
                check(errno == 0, "Cannot read project directory", prefix);
                break;
            }

            string name = fromStringz(ent.d_name.ptr).idup;
            if (Snapshot.hidden(name))
                continue;

            auto path = prefix ~ name;
            snapshot.visit(path, depth);

            auto entryName = name.toStringz;
            stat_t expected;
            check(fstatat(parent, entryName, &expected, AT_SYMLINK_NOFOLLOW) == 0
                    && !S_ISLNK(expected.st_mode), "Unreadable or linked project entry", path);
            check(S_ISREG(expected.st_mode) || S_ISDIR(expected.st_mode),
                    "Expected regular file", path);

            auto fd = openat(parent, entryName, flags);
            check(fd >= 0, "Unreadable or linked project entry", path);
            scope (exit)
                close(fd);
            stat_t info;
            check(fstat(fd, &info) == 0, "Cannot identify project entry", path);
            check(info.st_ino == expected.st_ino && info.st_dev == expected.st_dev,
                    "Project entry changed during snapshot", path);

            if (S_ISDIR(info.st_mode))
            {
                walk(fd, path ~ "/", depth + 1);
                continue;
            }

            check(S_ISREG(info.st_mode), "Expected regular file", path);
            if (!Snapshot.selects(name))
                continue;
            readSource(fd, path, info.st_size);
        }
    }

    walk(root, "", 0);
    return snapshot.project;
}

/// Hold every ancestor directory open without delete/write sharing throughout
/// enumeration. Inspect the opened entry itself before following or reading it.
version (Windows) Project snapshotProject(string directory, ModuleLimits limits = ModuleLimits.init)
{
    import core.sys.windows.windows;
    import std.file : dirEntries, DirEntry, SpanMode;
    import std.path : absolutePath, baseName;
    import std.utf : toUTF16z;
    import std.algorithm : min;

    auto snapshot = Snapshot(Project.init, limits);
    void walk(string filename, string relative, uint depth)
    {
        snapshot.visit(relative, depth);
        HANDLE handle = CreateFileW(filename.toUTF16z, GENERIC_READ, FILE_SHARE_READ, null,
                OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, null);
        check(handle != INVALID_HANDLE_VALUE, "Cannot open project entry", relative);
        scope (exit)
            CloseHandle(handle);
        BY_HANDLE_FILE_INFORMATION info;
        check(GetFileInformationByHandle(handle, &info) != 0
                && !(info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT),
                "Invalid or linked project entry", relative);

        if (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)
        {
            foreach (DirEntry entry; dirEntries(filename, SpanMode.shallow, false))
            {
                string name = baseName(entry.name);
                if (Snapshot.hidden(name))
                    continue;
                check(name.length && name[$ - 1] != '.' && name[$ - 1] != ' '
                        && !name.canFind(':'), "Ambiguous Windows project entry",
                        relative.length ? relative ~ "/" ~ name : name);
                walk(entry.name, relative.length ? relative ~ "/" ~ name : name, depth + 1);
            }

            return;
        }
        check(relative.length > 0 && GetFileType(handle) == FILE_TYPE_DISK,
                "Expected regular project file", relative);
        if (!Snapshot.selects(relative))
            return;
        auto data = snapshot.reserve(relative,
                (cast(ulong) info.nFileSizeHigh << 32) | info.nFileSizeLow);
        size_t offset;

        while (offset < data.length)
        {
            DWORD copied;
            check(ReadFile(handle, data.ptr + offset,
                    cast(DWORD) min(data.length - offset, DWORD.max), &copied, null) != 0
                    && copied > 0, "Cannot read project file", relative);
            offset += copied;
        }

        snapshot.add(relative, data);
    }

    require(directory.length && !directory.canFind('\0'), Failure.runtime, "Invalid project root");
    import std.ascii : isAlpha;

    auto root = absolutePath(directory);
    require(root.length >= 3 && isAlpha(root[0]) && root[1] == ':'
            && (root[2] == '/' || root[2] == '\\') && !root[2 .. $].canFind(':'),
            Failure.runtime, "Expected local drive project root");
    walk(root, "", 0);
    return snapshot.project;
}

// DUB source dependencies inherit the consumer's -unittest switch.
version (MeykolauTests)  : unittest
{
    import std.algorithm : startsWith;
    import std.conv : to;
    import std.exception : collectException, enforce;
    import std.file : mkdir, remove, rmdirRecurse, tempDir, write;

    version (Posix) import std.file : symlink;
    import std.path : buildPath;
    import std.uuid : randomUUID;

    auto root = buildPath(tempDir(), "Luau project " ~ randomUUID.toString);
    mkdir(root);
    scope (exit)
        rmdirRecurse(root);
    write(buildPath(root, "file.luau"), "return 42");
    ModuleLimits limits;
    limits.totalBytes = 8;

    try
    {
        snapshotProject(root, limits);
        enforce(false);
    }
    catch (LuauException ex)
    {
        enforce(ex.msg == "Project source limit: file.luau");
    }

    limits.totalBytes = 9;
    enforce(snapshotProject(root, limits).entry("file.luau") == "return 42");
    write(buildPath(root, "more.luau"), "1");

    try
    {
        snapshotProject(root, limits);
        enforce(false);
    }
    catch (LuauException ex)
    {
        enforce(ex.msg.startsWith("Project source limit: "));
    }

    enforce(entryLimit(size_t.max) == size_t.max);

    // Hidden entries cannot hold modules. They do not count, whatever they are.
    auto hidden = buildPath(root, ".cache");
    mkdir(hidden);
    limits.count = 1;
    limits.totalBytes = 100;
    remove(buildPath(root, "more.luau"));
    foreach (size_t i; 0 .. entryLimit(limits.count) + 1)
        write(buildPath(hidden, i.to!string ~ ".luau"), "return 1");
    write(buildPath(root, ".settings.luau"), "return 1");
    enforce(snapshotProject(root, limits).paths == ["file.luau"]);

    LuauException refused = collectException!LuauException(
            snapshotProject(buildPath(root, "missing"), limits));
    enforce(refused && refused.msg.startsWith("Cannot open"));

    // Every other entry counts, also one that is no source.
    foreach (size_t i; 0 .. entryLimit(limits.count))
        write(buildPath(root, i.to!string ~ ".txt"), "");
    refused = collectException!LuauException(snapshotProject(root, limits));
    enforce(refused && refused.msg.startsWith("Project entry limit: "));
    foreach (size_t i; 0 .. entryLimit(limits.count))
        remove(buildPath(root, i.to!string ~ ".txt"));

    // A refusal names the entry.
    auto deep = buildPath(root, "parts");
    mkdir(deep);
    write(buildPath(deep, "wheel.luau"), "return 1");
    refused = collectException!LuauException(snapshotProject(root, limits));
    enforce(refused.msg == "Project source limit: parts/wheel.luau"
            || refused.msg == "Project source limit: file.luau", refused.msg);
    version (Posix)
    {
        limits.count = 8;
        symlink(buildPath(root, "file.luau"), buildPath(deep, "linked.luau"));
        refused = collectException!LuauException(snapshotProject(root, limits));
        enforce(refused.msg == "Unreadable or linked project entry: parts/linked.luau", refused.msg);
    }
}

// One compilation serves every runtime, and reports every source that does not compile.
unittest
{
    import meykolau.runtime : Runtime, RuntimeOptions;
    import std.exception : assertThrown, collectException, enforce;

    Project project;
    project.sources = [
        "main.luau": "return require('./parts/b') + 1",
        "parts/b.luau": "return 2"
    ];
    auto compiled = project.compile;
    enforce(compiled.paths == project.paths
            && compiled.entry("main.luau") == project.entry("main.luau"));
    foreach (_; 0 .. 2)
    {
        auto rt = new Runtime;
        scope (exit)
            rt.close();
        rt.addProject(compiled);
        foreach (path, chunk; compiled.chunks)
            enforce(rt.precompiled("@project/" ~ path[0 .. $ - 5]) is chunk);
        enforce(rt.importModule!int("@project/main") == 3);
    }

    RuntimeOptions options;
    options.compile = CompileOptions(true, 4);
    auto other = new Runtime(options);
    scope (exit)
        other.close();
    // The options of a runtime rule what it compiles, and a chunk brings its own.
    assertThrown!LuauException(other.addProject(project));
    other.addProject(compiled);
    enforce(other.importModule!int("@project/main") == 3);

    project.sources["a.luau"] = "local =";
    project.sources["parts/c.luau"] = "\n\nend";
    LuauException failure = collectException!LuauException(project.compile);
    enforce(failure.diagnostic.kind == Failure.compilation
            && failure.diagnostic.source == "@project/a.luau" && failure.diagnostic.line == 1);
    import std.algorithm : startsWith;
    import std.string : splitLines;

    string[] lines = failure.msg.splitLines;
    enforce(lines.length == 2 && lines[0].startsWith("@project/a.luau:1:")
            && lines[1].startsWith("@project/parts/c.luau:3:"), failure.msg);
    CompileOptions small;
    small.maxSourceBytes = 4;
    enforce(collectException!LuauException(project.compile(small)).diagnostic.kind == Failure.limit);
}
