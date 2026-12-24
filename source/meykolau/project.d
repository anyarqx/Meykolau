module meykolau.project;

import meykolau.compiler;
import meykolau.modules : ModuleLimits;
import std.algorithm : canFind, endsWith;

/// A finite set of Luau sources held in memory. See `snapshotProject`.
struct Project
{
    private string[string] sources;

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

    package(meykolau) void each(scope void delegate(string, string) visit) const
    {
        foreach (path, text; sources)
            visit("@project/" ~ path, text);
    }
}

/// Admission shared by every platform. Only the way to read an entry differs.
private struct Snapshot
{
    Project project;
    private ModuleLimits limits;
    private size_t entries, totalBytes;

    void visit(uint depth)
    {
        require(depth < 32, Failure.runtime, "Directory depth limit");
        require(++entries <= entryLimit(limits.count), Failure.runtime, "Project entry limit");
    }

    static bool selects(string path)
    {
        return path.endsWith(".luau") && !path.endsWith(".d.luau");
    }

    /// Admit a source and return the storage that must be filled before `add`.
    char[] reserve(ulong size)
    {
        require(project.sources.length < limits.count && size <= limits.sourceBytes
                && size <= limits.totalBytes - totalBytes, Failure.runtime,
                "Project source limit");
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
    void walk(int parent, string prefix, uint depth)
    {
        auto copy = dup(parent);
        require(copy >= 0, Failure.runtime, "Cannot duplicate directory handle");
        auto dir = fdopendir(copy);
        if (!dir)
            close(copy);
        require(dir !is null, Failure.runtime, "Cannot enumerate project");
        scope (exit)
            closedir(dir);
        while (true)
        {
            errno = 0;
            auto ent = readdir(dir);
            if (ent is null)
            {
                require(errno == 0, Failure.runtime, "Cannot read project directory");
                break;
            }
            auto name = fromStringz(ent.d_name.ptr).idup;
            if (name == "." || name == "..")
                continue;
            snapshot.visit(depth);
            auto entryName = name.toStringz;
            stat_t expected;
            require(fstatat(parent, entryName, &expected, AT_SYMLINK_NOFOLLOW) == 0
                    && !S_ISLNK(expected.st_mode), Failure.runtime,
                    "Unreadable or linked project entry");
            require(S_ISREG(expected.st_mode) || S_ISDIR(expected.st_mode),
                    Failure.runtime, "Expected regular file");
            auto fd = openat(parent, entryName, flags);
            require(fd >= 0, Failure.runtime, "Unreadable or linked project entry");
            scope (exit)
                close(fd);
            stat_t info;
            require(fstat(fd, &info) == 0, Failure.runtime, "Cannot identify project entry");
            require(info.st_ino == expected.st_ino && info.st_dev == expected.st_dev,
                    Failure.runtime, "Project entry changed during snapshot");
            auto path = prefix ~ name;
            if (S_ISDIR(info.st_mode))
            {
                walk(fd, path ~ "/", depth + 1);
                continue;
            }
            require(S_ISREG(info.st_mode), Failure.runtime, "Expected regular file");
            if (!Snapshot.selects(name))
                continue;
            // A negative size becomes larger than every limit.
            auto data = snapshot.reserve(info.st_size);
            size_t offset;
            while (offset < data.length)
            {
                auto n = read(fd, data.ptr + offset, data.length - offset);
                require(n > 0, Failure.runtime, "Project file changed during snapshot");
                offset += n;
            }
            char extra;
            require(read(fd, &extra, 1) == 0, Failure.runtime,
                    "Project file changed during snapshot");
            snapshot.add(path, data);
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
    import std.file : dirEntries, SpanMode;
    import std.path : absolutePath, baseName;
    import std.utf : toUTF16z;
    import std.algorithm : min;

    auto snapshot = Snapshot(Project.init, limits);
    void walk(string filename, string relative, uint depth)
    {
        snapshot.visit(depth);
        HANDLE handle = CreateFileW(filename.toUTF16z, GENERIC_READ, FILE_SHARE_READ, null,
                OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, null);
        require(handle != INVALID_HANDLE_VALUE, Failure.runtime, "Cannot open project entry");
        scope (exit)
            CloseHandle(handle);
        BY_HANDLE_FILE_INFORMATION info;
        require(GetFileInformationByHandle(handle, &info) != 0
                && !(info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT),
                Failure.runtime, "Invalid or linked project entry");
        if (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)
        {
            foreach (entry; dirEntries(filename, SpanMode.shallow, false))
            {
                auto name = baseName(entry.name);
                require(name.length && name[$ - 1] != '.' && name[$ - 1] != ' '
                        && !name.canFind(':'), Failure.runtime, "Ambiguous Windows project entry");
                walk(entry.name, relative.length ? relative ~ "/" ~ name : name, depth + 1);
            }
            return;
        }
        require(relative.length > 0 && GetFileType(handle) == FILE_TYPE_DISK,
                Failure.runtime, "Expected regular project file");
        if (!Snapshot.selects(relative))
            return;
        auto data = snapshot.reserve((cast(ulong) info.nFileSizeHigh << 32) | info.nFileSizeLow);
        size_t offset;
        while (offset < data.length)
        {
            DWORD copied;
            require(ReadFile(handle, data.ptr + offset,
                    cast(DWORD) min(data.length - offset, DWORD.max), &copied, null) != 0
                    && copied > 0, Failure.runtime, "Cannot read project file");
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
    import std.exception : enforce;
    import std.file : mkdir, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.uuid : randomUUID;

    auto root = buildPath(tempDir(), "Luau project " ~ randomUUID.toString);
    mkdir(root);
    scope (exit)
        rmdirRecurse(root);
    write(buildPath(root, "file.luau"), "return 42");
    ModuleLimits limits;
    limits.sourceBytes = 8;
    try
    {
        snapshotProject(root, limits);
        enforce(false);
    }
    catch (LuauException ex)
    {
        enforce(ex.msg == "Project source limit");
    }
    limits.sourceBytes = 9;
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
        enforce(ex.msg == "Project source limit");
    }
    enforce(entryLimit(size_t.max) == size_t.max);
}
