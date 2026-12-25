module meykolau.modules;

import meykolau.compiler;
import meykolau.vm;
import meykolau.schema : analysisHeader;
import std.algorithm : canFind, startsWith, endsWith;
import std.array : split, join;
import std.ascii : isAlphaNum;
import std.uni : toLower;
import std.sumtype : match;

private bool component(string text) @safe pure nothrow @nogc
{
    if (!text.length || text.length > 128)
        return false;
    foreach (c; text)
        if (!isAlphaNum(c) && c != '-' && c != '_')
            return false;
    return true;
}

private bool isRoot(string name) @safe pure nothrow @nogc
{
    return name == "@std" || name == "@native" || name == "@project";
}

private string canonicalRequest(string id, out string[] parts)
{
    demand(id.length <= 200 && id.endsWith(".luau"), Failure.moduleLoad,
            "Expected a name such as @project/main.luau, got " ~ id);
    string path = id[0 .. $ - 5];
    parts = path.split("/");
    demand(parts.length > 1 && parts.length <= 32 && isRoot(parts[0]),
            Failure.moduleLoad, "A module lives below @std, @native or @project: " ~ id);
    foreach (p; parts[1 .. $])
        demand(component(p), Failure.moduleLoad, "Invalid name \"" ~ p ~ "\" in the module " ~ id);

    if (path.endsWith("/init"))
        path = path[0 .. $ - 5];
    demand(path.canFind('/'), Failure.moduleLoad, "A root cannot be a module: " ~ id);
    return path;
}

/// Turn a host's canonical source ID into its absolute require request.
string moduleRequest(string sourceId)
{
    string[] parts;
    return canonicalRequest(sourceId, parts);
}

/// Bounds of the module catalog of one runtime.
struct ModuleLimits
{
    /// Modules, and remembered import spellings.
    size_t count = 512;
    size_t totalBytes = 8 << 20;
    /// Modules that can initialize one inside another.
    uint dependencyDepth = 32;
}

private final class Unit
{
    string id, key, source;
    Diagnostic failure;
    Value result;
    string projection;
    Chunk artifact;
    /// A Luau library of the host compiles itself on its first import and receives `argument`.
    Chunk function() library;
    Function argument;
    void delegate(Value) ready;
    bool nativeExport;
    /// See `Modules.restrict`.
    bool restricted;
    Unit[] importers;
    enum State
    {
        unloaded,
        loading,
        loaded,
        failed
    }

    State state;
}

package(meykolau) final class Modules
{
    private VM vm;
    private ModuleLimits limits;
    private CompileOptions profile;

    // The catalog.
    private Unit[string] index;
    private string[string] spelling, aliases;
    private size_t bytes;
    /// Units that the host did not ask for. They do not count against its limits.
    private size_t libraries;

    // Cache only successful path resolutions. Bound spelling variants separately
    // from module values so arbitrary requests cannot grow the catalog.
    private Unit[string][string] resolved;
    private size_t resolutionCount;

    /// The modules that are loading, from the outermost to the innermost.
    private string[] chain;
    /// Cached successes and failures.
    size_t loaded, failed;

    this(VM vm, ModuleLimits limits, CompileOptions profile)
    {
        this.vm = vm;
        this.limits = limits;
        this.profile = profile;
    }

    @property size_t count() const
    {
        return index.length - libraries;
    }

    @property bool initializing() const
    {
        return chain.length != 0;
    }

    void addAlias(string name, string root)
    {
        vm.configuring("the alias " ~ name);
        demand(root.length <= 200, Failure.moduleLoad,
                "The root of the alias " ~ name ~ " is too long");
        demand(component(name) && !["native", "std", "project",
            "self"].canFind(name.toLower) && name !in aliases, Failure.moduleLoad,
                "Invalid, reserved or duplicate alias " ~ name);
        foreach (string existing; aliases.byKey)
            demand(name.toLower != existing.toLower, Failure.moduleLoad,
                    "The aliases " ~ existing ~ " and " ~ name ~ " differ only in case");

        string[] parts = root.split("/");
        demand(parts.length <= 32 && isRoot(parts[0]), Failure.moduleLoad,
                "An alias points below @std, @native or @project: " ~ root);
        foreach (p; parts[1 .. $])
            demand(component(p), Failure.moduleLoad,
                    "Invalid name \"" ~ p ~ "\" in the root of the alias " ~ name);
        aliases[name] = root;
    }

    void add(string id, string source)
    {
        demand(source.length <= profile.maxSourceBytes, Failure.limit,
                "Source exceeds byte limit: " ~ id);
        admit(id, source);
    }

    private Unit admit(string id, string source)
    {
        vm.configuring(id);
        demand(!source.startsWith(analysisHeader), Failure.moduleLoad,
                "Analysis projection cannot be loaded: " ~ id);

        string[] parts;
        auto path = canonicalRequest(id, parts);
        demand(path !in index, Failure.moduleLoad, "Two sources for the module " ~ path);
        demand(count < limits.count && source.length <= limits.totalBytes - bytes,
                Failure.limit, "Module budget exceeded at " ~ id);
        reserveSpelling(parts);

        auto unit = new Unit;
        unit.id = id;
        unit.key = path;
        unit.source = source;
        index[path] = unit;
        bytes += source.length;
        return unit;
    }

    /// Refuse a path that differs from a known one only in case. Some file systems hold one of them.
    private void reserveSpelling(const string[] parts)
    {
        string[] paths;
        foreach (i; 2 .. parts.length + 1)
            paths ~= parts[0 .. i].join("/");

        foreach (string path; paths)
        {
            auto known = path.toLower in spelling;
            demand(!known || *known == path, Failure.moduleLoad,
                    *known ~ " and " ~ path ~ " differ only in case");
        }
        foreach (string path; paths)
            spelling[path.toLower] = path;
    }

    /// Hide a module from everybody but the host and these modules, which can import it only while they
    /// load. A function of an importer that a script calls later has no such right, whatever it is asked
    /// to call.
    void restrict(string name, const(string)[] importers)
    {
        Unit known(string request)
        {
            vm.configuring(request);
            Unit* unit = request in index;
            demand(unit !is null, Failure.moduleLoad, "Unknown module " ~ request);
            return *unit;
        }

        Unit unit = known(name);
        demand(!unit.restricted, Failure.moduleLoad,
                "The importers of " ~ name ~ " are known already");
        foreach (string importer; importers)
        {
            demand(importer != name, Failure.moduleLoad, name ~ " cannot import itself");
            unit.importers ~= known(importer);
        }
        unit.restricted = true;
        if (unit.nativeExport)
            vm.concealModule(name);
    }

    private bool admits(const Unit unit, string caller) const
    {
        if (!unit.restricted || !caller.length)
            return true;
        if (!chain.length)
            return false;
        foreach (const Unit importer; unit.importers)
            if (importer.id == caller && importer.key == chain[$ - 1])
                return true;
        return false;
    }

    version (MeykolauTests) Chunk artifact(string id)
    {
        return index[id].artifact;
    }

    void add(Chunk artifact)
    {
        require(artifact !is null, Failure.argument, "Expected compiled chunk");
        admit(artifact.sourceName, artifact.source).artifact = artifact;
    }

    private string resolve(string caller, string spec)
    {
        require(spec.length && spec.length <= 256, Failure.moduleLoad, "Invalid module request");
        size_t floor;
        auto input = spec.split("/");
        auto parts = anchor(caller, spec, input, floor);

        foreach (p; input)
        {
            if (p == ".")
                continue;
            if (p == "..")
            {
                demand(parts.length > floor, Failure.moduleLoad,
                        "Module path escapes its root: " ~ spec);
                parts.length--;
                continue;
            }

            demand(parts.length < 32 && component(p), Failure.moduleLoad,
                    "Invalid name \"" ~ p ~ "\" in " ~ spec);
            parts ~= p;
        }
        return parts.join("/");
    }

    /// The directory from which a request starts. It takes the prefix off `input`, and `floor` tells how
    /// many parts `..` cannot leave.
    private string[] anchor(string caller, string spec, ref string[] input, out size_t floor)
    {
        floor = 1;
        if (spec[0] != '@')
            return directoryOf(caller, spec, input[0]);

        immutable string prefix = input[0];
        input = input[1 .. $];
        if (prefix.toLower == "@self")
        {
            require(caller.endsWith("/init.luau") && caller.startsWith("@"),
                    Failure.moduleLoad, "@self requires an init.luau module");
            return caller[0 .. $ - "/init.luau".length].split("/");
        }

        string* root = prefix[1 .. $] in aliases;
        if (!root)
            return [prefix];
        string[] parts = (*root).split("/");
        floor = parts.length;
        return parts;
    }

    private static string[] directoryOf(string caller, string spec, string first)
    {
        demand(spec.startsWith("./") || spec.startsWith("../"), Failure.moduleLoad,
                "Expected a relative or aliased path" ~ (component(first)
                    ? ", such as \"./" ~ spec ~ "\"" : ""));
        string[] parts = caller.split("/");
        demand(parts.length > 1 && parts[0].startsWith("@"), Failure.moduleLoad,
                "The script " ~ caller ~ " is outside every module root");

        // The siblings of an `init.luau` are those of its package.
        immutable depth = caller.endsWith("/init.luau") && parts.length > 2 ? 2 : 1;
        return parts[0 .. $ - depth];
    }

    private static LuauException loadFailure(const Unit unit)
    {
        auto failure = unit.failure;
        return new LuauException(failure.kind, failure.message, null,
                failure.source, failure.trace);
    }

    /// Resolve a request of the module `caller`, or of the host if it is empty, and run what it names
    /// the first time.
    Value lookup(string caller, string request)
    {
        auto unit = find(caller, request);
        // The same words as for a module that does not exist.
        demand(admits(unit, caller), Failure.moduleLoad, "Module not found: " ~ unit.key);
        final switch (unit.state)
        {
        case Unit.State.loaded:
            return unit.result;
        case Unit.State.failed:
            throw loadFailure(unit);
        case Unit.State.loading:
            throw new LuauException(Failure.moduleLoad,
                    "Module cycle: " ~ (chain ~ unit.key).join(" -> "));
        case Unit.State.unloaded:
            return load(unit);
        }
    }

    private Unit find(string caller, string request)
    {
        if (auto paths = caller in resolved)
        {
            if (auto known = request in *paths)
                return *known;
        }

        auto key = resolve(caller, request);
        auto unit = key in index;
        demand(unit !is null, Failure.moduleLoad, "Module not found: " ~ key);
        if (resolutionCount < limits.count)
        {
            resolved[caller][request] = *unit;
            ++resolutionCount;
        }
        return *unit;
    }

    private Value load(Unit unit)
    {
        if (vm.predicate)
            vm.effect();
        require(chain.length < limits.dependencyDepth, Failure.moduleLoad,
                "Module dependency depth limit");
        chain ~= unit.key;
        scope (exit)
            chain.length--;
        unit.state = Unit.State.loading;

        try
            unit.result = run(unit);
        catch (Exception failure)
            throw record(unit, failure);

        unit.state = Unit.State.loaded;
        unit.artifact = null;
        ++loaded;
        return unit.result;
    }

    private Value run(Unit unit)
    {
        // Compilation cannot be interrupted. A task that runs out of time leaves the bytecode
        // to the next import, which would otherwise spend the same time again.
        if (!unit.artifact)
            unit.artifact = unit.library ? unit.library() : compile(unit.source, unit.id, profile);
        auto entry = vm.load(unit.artifact);
        scope (exit)
            entry.release();

        Value result = unit.library ? entry.callAs!Value(unit.key,
                unit.argument) : entry.callAs!Value(unit.key);
        demand(!result.match!(value =>  is(typeof(value) == typeof(null))),
                Failure.moduleLoad, unit.key ~ " must return exactly one value");
        if (unit.ready)
            unit.ready(result);
        return result;
    }

    /// Keep the failure of a module for the next imports, and return what this one receives.
    private LuauException record(Unit unit, Exception failure)
    {
        auto script = cast(LuauException) failure;
        immutable interrupted = script && (script.diagnostic.kind == Failure.timeout
                || script.diagnostic.kind == Failure.cancelled);
        if (interrupted)
        {
            // The importing task ran out of time or was cancelled. That says nothing about the module,
            // so the next import starts it again.
            unit.state = Unit.State.unloaded;
            return script;
        }

        unit.failure = script ? Diagnostic(Failure.moduleLoad, script.msg,
                unit.id, script.diagnostic.trace) : Diagnostic(Failure.moduleLoad,
                "Module initialization failed", unit.id, "");
        unit.state = Unit.State.failed;
        ++failed;
        return loadFailure(unit);
    }

    /// Add a Luau module of this library. Only a script that imports it pays for it. `ready` sees the
    /// result once.
    void addLibrary(string id, Chunk function() library, Function argument,
            string projection, void delegate(Value) ready)
    {
        auto unit = new Unit;
        unit.id = id ~ ".luau";
        unit.key = id;
        unit.nativeExport = true;
        unit.projection = projection;
        unit.library = library;
        unit.argument = argument;
        unit.ready = ready;
        index[id] = unit;
        ++libraries;
    }

    void addValue(string id, Table value, string projection = null)
    {
        Table retained = value.retain();
        scope (failure)
            retained.release();
        auto unit = admit(id ~ ".luau", "");
        unit.nativeExport = true;
        unit.projection = projection;
        unit.result = Value(retained);
        unit.state = Unit.State.loaded;
        ++loaded;
    }

    // An isolated tooling tree is derived exclusively from this runtime's catalog.
    string[string] analysisFiles(string identity = "@host")
    {
        import std.json : JSONValue;

        string[string] files;
        JSONValue config, roots;
        foreach (root; ["project", "std", "native"])
            roots[root] = "./" ~ root;
        foreach (name, absolute; aliases)
            roots[name] = "./" ~ absolute[1 .. $];
        config["aliases"] = roots;
        files[".luaurc"] = config.toPrettyString();
        files["api.d.luau"] = vm.api.definitions;
        files["api-docs.json"] = vm.api.editorDocumentation(identity);
        JSONValue settings;
        settings["luau-lsp.platform.type"] = "standard";
        settings["luau-lsp.types.roblox"] = false;
        settings["luau-lsp.sourcemap.enabled"] = false;
        settings["luau-lsp.fflags.sync"] = false;
        settings["luau-lsp.fflags.enableNewSolver"] = true;
        settings["luau-lsp.types.definitionFiles"] = [identity: "api.d.luau"];
        settings["luau-lsp.types.documentationFiles"] = ["api-docs.json"];
        files[".vscode/settings.json"] = settings.toPrettyString();

        foreach (canonical, Unit unit; index)
        {
            if (unit.restricted)
                continue;
            string path = unit.id[1 .. $];
            if (!unit.nativeExport)
                files[path] = unit.source;
            else
                files[path] = unit.projection.length ? unit.projection
                    : vm.api.moduleStub(canonical);
        }

        return files;
    }

    void close()
    {
        resolved = null;
        index = null;
        spelling = null;
        aliases = null;
    }
}

// Keep library tests separate from consumer test builds. An importer that runs out of time leaves
// the bytecode to the next one.
version (MeykolauTests)  : unittest
{
    import core.time : msecs;
    import std.array : replicate;
    import std.exception : collectException, enforce;

    auto vm = new VM;
    scope (exit)
        vm.close();
    auto modules = new Modules(vm, ModuleLimits.init, CompileOptions.init);
    enum method = "t.f = function(a, b) if a then return a + b end return b end\n";
    modules.add("@project/large.luau", "local t = {}\n" ~ method.replicate(9000) ~ "return t");
    Unit unit = modules.index["@project/large"];
    auto lookup = vm.bind((string name) => modules.lookup(vm.caller(), name));
    vm.install("import", lookup);
    auto importer = vm.load(compile("import('@project/large')", "importer"));
    vm.restrictExecution(1.msecs);
    LuauException failure = collectException!LuauException(importer.call());
    enforce(failure && failure.diagnostic.kind == Failure.timeout);
    enforce(unit.state == Unit.State.unloaded && unit.artifact !is null);
    vm.restrictExecution();
    importer.call();
    enforce(unit.state == Unit.State.loaded && unit.artifact is null);
}
