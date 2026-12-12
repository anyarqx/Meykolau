module meykolau.project;

import meykolau.compiler;
import meykolau.modules : ModuleLimits;
import std.algorithm : endsWith, startsWith, canFind;

struct Project
{
    private string[string] sources;

    /// Canonical source names relative to the authorized root.
    @property string[] paths() const
    {
        import std.algorithm : sort;

        return sources.keys.sort.release;
    }

    string entry(string relative) const
    {
        if (auto source = relative in sources)
            return *source;
        throw new LuauException(Failure.runtime, "Project source not found");
    }

    package(meykolau) void each(scope void delegate(string, string) visit) const
    {
        foreach (path, text; sources)
            visit("@project/" ~ path, text);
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
    import core.sys.posix.dirent : DIR, closedir, readdir;
    import core.sys.posix.fcntl : open, openat, AT_SYMLINK_NOFOLLOW, O_CLOEXEC,
        O_NOFOLLOW, O_RDONLY, O_DIRECTORY, O_NONBLOCK;
    import core.sys.posix.sys.stat : stat_t, fstat, fstatat, S_ISDIR, S_ISREG, S_ISLNK;
    import core.sys.posix.unistd : close, read, dup;
    import core.stdc.errno : errno;
    import std.string : toStringz, fromStringz;

    void check(bool ok, string message)
    {
        if (!ok)
            throw new LuauException(Failure.runtime, message);
    }

    check(directory.length && !directory.canFind('\0'), "Invalid project root");
    enum flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK;
    while (directory.length > 1 && directory[$ - 1] == '/')
        directory = directory[0 .. $ - 1];
    auto root = open(directory.toStringz, flags | O_DIRECTORY);
    check(root >= 0, "Cannot open authorized project root");
    scope (exit)
        close(root);
    Project project;
    size_t total, entries;
    void walk(int parent, string prefix, uint depth)
    {
        check(depth < 32, "Directory depth limit");
        auto copy = dup(parent);
        check(copy >= 0, "Cannot duplicate directory handle");
        auto dir = fdopendir(copy);
        if (!dir)
            close(copy);
        check(dir !is null, "Cannot enumerate project");
        scope (exit)
            closedir(dir);
        while (true)
        {
            errno = 0;
            auto ent = readdir(dir);
            if (ent is null)
            {
                check(errno == 0, "Cannot read project directory");
                break;
            }
            auto name = fromStringz(ent.d_name.ptr).idup;
            if (name == "." || name == "..")
                continue;
            check(++entries <= entryLimit(limits.count), "Project entry limit");
            auto entryName = name.toStringz;
            stat_t expected;
            check(fstatat(parent, entryName, &expected, AT_SYMLINK_NOFOLLOW) == 0
                    && !S_ISLNK(expected.st_mode), "Unreadable or linked project entry");
            check(S_ISREG(expected.st_mode) || S_ISDIR(expected.st_mode), "Expected regular file");
            auto fd = openat(parent, entryName, flags);
            check(fd >= 0, "Unreadable or linked project entry");
            scope (exit)
                close(fd);
            stat_t info;
            check(fstat(fd, &info) == 0, "Cannot identify project entry");
            check(info.st_ino == expected.st_ino && info.st_dev == expected.st_dev,
                    "Project entry changed during snapshot");
            auto path = prefix ~ name;
            if (S_ISDIR(info.st_mode))
            {
                walk(fd, path ~ "/", depth + 1);
                continue;
            }
            check(S_ISREG(info.st_mode), "Expected regular file");
            if (!name.endsWith(".luau") || name.endsWith(".d.luau"))
                continue;
            check(project.sources.length < limits.count && info.st_size >= 0
                    && info.st_size <= limits.sourceBytes
                    && info.st_size <= limits.totalBytes - total, "Project source limit");
            char[] data = new char[cast(size_t) info.st_size];
            size_t offset;
            while (offset < data.length)
            {
                auto n = read(fd, data.ptr + offset, data.length - offset);
                check(n > 0, "Project file changed during snapshot");
                offset += n;
            }
            char extra;
            check(read(fd, &extra, 1) == 0, "Project file changed during snapshot");
            total += data.length;
            project.sources[path] = cast(string) data;
        }
    }

    walk(root, "", 0);
    return project;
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

    Project project;
    size_t total, entries;
    void check(bool ok, string message)
    {
        if (!ok)
            throw new LuauException(Failure.runtime, message);
    }

    void walk(string filename, string relative, uint depth)
    {
        check(depth < 32 && ++entries <= entryLimit(limits.count), "Project entry limit");
        HANDLE handle = CreateFileW(filename.toUTF16z, GENERIC_READ, FILE_SHARE_READ, null,
                OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, null);
        check(handle != INVALID_HANDLE_VALUE, "Cannot open project entry");
        scope (exit)
            CloseHandle(handle);
        BY_HANDLE_FILE_INFORMATION info;
        check(GetFileInformationByHandle(handle, &info) != 0
                && !(info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT),
                "Invalid or linked project entry");
        if (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)
        {
            foreach (entry; dirEntries(filename, SpanMode.shallow, false))
            {
                auto name = baseName(entry.name);
                check(name.length && name[$ - 1] != '.' && name[$ - 1] != ' '
                        && !name.canFind(':'), "Ambiguous Windows project entry");
                walk(entry.name, relative.length ? relative ~ "/" ~ name : name, depth + 1);
            }
            return;
        }
        check(relative.length > 0 && GetFileType(handle) == FILE_TYPE_DISK,
                "Expected regular project file");
        if (!relative.endsWith(".luau") || relative.endsWith(".d.luau"))
            return;
        ulong size = (cast(ulong) info.nFileSizeHigh << 32) | info.nFileSizeLow;
        check(project.sources.length < limits.count && size <= limits.sourceBytes
                && size <= limits.totalBytes - total, "Project source limit");
        auto data = new char[cast(size_t) size];
        size_t offset;
        while (offset < data.length)
        {
            DWORD copied;
            check(ReadFile(handle, data.ptr + offset,
                    cast(DWORD) min(data.length - offset, DWORD.max), &copied, null) != 0
                    && copied > 0, "Cannot read project file");
            offset += copied;
        }
        total += data.length;
        project.sources[relative] = cast(string) data;
    }

    check(directory.length && !directory.canFind('\0'), "Invalid project root");
    import std.ascii : isAlpha;

    auto root = absolutePath(directory);
    check(root.length >= 3 && isAlpha(root[0]) && root[1] == ':'
            && (root[2] == '/' || root[2] == '\\')
            && !root[2 .. $].canFind(':'), "Expected local drive project root");
    walk(root, "", 0);
    return project;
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
