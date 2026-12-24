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

private string canonicalRequest(string id, out string[] parts)
{
    require(id.length <= 200 && id.endsWith(".luau"), Failure.moduleLoad,
            "Expected canonical .luau source name");
    auto path = id[0 .. $ - 5];
    parts = path.split("/");
    require(parts.length > 1 && parts.length <= 32 && [
        "@std", "@native", "@project"
    ].canFind(parts[0]), Failure.moduleLoad, "Invalid module root");
    foreach (p; parts[1 .. $])
        require(component(p), Failure.moduleLoad, "Invalid module component");
    if (path.endsWith("/init"))
        path = path[0 .. $ - 5];
    require(path.canFind('/'), Failure.moduleLoad, "Ambiguous module");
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
    size_t sourceBytes = 1 << 20;
    uint aliases = 128;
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
    bool nativeExport;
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
    private Unit[string] index;
    private string[string] spelling, aliases;
    private size_t bytes;
    private bool releaseProfile;
    // Cache only successful path resolutions. Bound spelling variants separately
    // from module values so arbitrary requests cannot grow the catalog.
    private Unit[string][string] resolved;
    private size_t resolutionCount;
    private string[] chain;
    this(VM vm, ModuleLimits limits, bool releaseProfile = false)
    {
        this.vm = vm;
        this.limits = limits;
        this.releaseProfile = releaseProfile;
    }

    /// Cached successes and failures.
    size_t loaded, failed;

    @property size_t count() const
    {
        return index.length;
    }

    @property bool initializing() const
    {
        return chain.length != 0;
    }

    void addAlias(string name, string root)
    {
        require(vm.phase == Phase.configuring, Failure.moduleLoad, "Module configuration sealed");
        require(root.length <= 200 && aliases.length < limits.aliases,
                Failure.moduleLoad, "Module alias limit");
        require(component(name) && !["native", "std", "project",
            "self"].canFind(name.toLower) && name !in aliases,
                Failure.moduleLoad, "Invalid or reserved alias");
        foreach (existing; aliases.byKey)
            require(name.toLower != existing.toLower, Failure.moduleLoad, "Alias case collision");
        auto parts = root.split("/");
        require(parts.length <= 32 && ["@std", "@native",
            "@project"].canFind(parts[0]), Failure.moduleLoad, "Invalid alias root");
        foreach (p; parts[1 .. $])
            require(component(p), Failure.moduleLoad, "Invalid alias component");
        aliases[name] = root;
    }

    Unit add(string id, string source)
    {
        require(vm.phase == Phase.configuring, Failure.moduleLoad, "Module configuration sealed");
        require(!source.startsWith(analysisHeader), Failure.moduleLoad,
                "Analysis projection cannot be loaded");
        string[] parts;
        auto path = canonicalRequest(id, parts);
        require(path !in index, Failure.moduleLoad, "Ambiguous module");
        require(index.length < limits.count && source.length <= limits.sourceBytes
                && source.length <= vm.sourceByteLimit && source.length <= limits.totalBytes - bytes,
                Failure.limit, "Module budget exceeded");
        string prefix = parts[0];
        foreach (p; parts[1 .. $])
        {
            prefix ~= "/" ~ p;
            auto folded = prefix.toLower;
            if (auto existing = folded in spelling)
                require(*existing == prefix, Failure.moduleLoad, "Module case collision");
        }
        prefix = parts[0];
        foreach (p; parts[1 .. $])
        {
            prefix ~= "/" ~ p;
            spelling[prefix.toLower] = prefix;
        }
        auto unit = new Unit;
        unit.id = id;
        unit.key = path;
        unit.source = source;
        index[path] = unit;
        bytes += source.length;
        return unit;
    }

    void add(Chunk artifact)
    {
        require(artifact !is null && artifact.options.releaseProfile == releaseProfile,
                Failure.moduleLoad, "Module compile profile mismatch");
        add(artifact.sourceName, artifact.source).artifact = artifact;
    }

    private string resolve(string caller, string spec)
    {
        require(spec.length && spec.length <= 256, Failure.moduleLoad, "Invalid module request");
        auto input = spec.split("/");
        string[] parts;
        size_t floor = 1;
        if (spec[0] == '@')
        {
            if (input[0].toLower == "@self")
            {
                require(caller.endsWith("/init.luau") && caller.startsWith("@"),
                        Failure.moduleLoad, "@self requires an init.luau module");
                parts = caller[0 .. $ - 10].split("/");
            }
            else if (auto root = input[0][1 .. $] in aliases)
            {
                parts = (*root).split("/");
                floor = parts.length;
            }
            else
                parts = [input[0]];
            input = input[1 .. $];
        }
        else
        {
            require(spec.startsWith("./") || spec.startsWith("../"),
                    Failure.moduleLoad, "Expected relative or aliased path");
            parts = caller.split("/");
            require(parts.length > 1 && parts[0].startsWith("@"),
                    Failure.moduleLoad, "No module root for caller");
            parts.length--;
            if (caller.endsWith("/init.luau") && parts.length > 1)
                parts.length--;
        }
        foreach (p; input)
        {
            if (p == ".")
                continue;
            if (p == "..")
            {
                require(parts.length > floor, Failure.moduleLoad, "Module path escapes root");
                parts.length--;
            }
            else
            {
                require(parts.length < 32 && component(p), Failure.moduleLoad,
                        "Invalid import component");
                parts ~= p;
            }
        }
        return parts.join("/");
    }

    Value lookup(string request)
    {
        auto caller = vm.caller();
        Unit unit;
        if (auto paths = caller in resolved)
            if (auto found = request in *paths)
                unit = *found;
        if (!unit)
        {
            auto key = resolve(caller, request);
            auto ptr = key in index;
            if (!ptr)
                throw new LuauException(Failure.moduleLoad, "Module not found: " ~ key);
            unit = *ptr;
            if (resolutionCount < limits.count)
            {
                resolved[caller][request] = unit;
                ++resolutionCount;
            }
        }
        final switch (unit.state)
        {
        case Unit.State.loaded:
            return unit.result;
        case Unit.State.failed:
            throw new LuauException(unit.failure.kind,
                    unit.failure.message, unit.failure.source, unit.failure.trace);
        case Unit.State.loading:
            throw new LuauException(Failure.moduleLoad,
                    "Module cycle: " ~ (chain ~ unit.key).join(" -> "));
        case Unit.State.unloaded:
            if (vm.predicate)
                vm.effect();
            break;
        }
        require(chain.length < limits.dependencyDepth, Failure.moduleLoad,
                "Module dependency depth limit");
        chain ~= unit.key;
        scope (exit)
            chain.length--;
        unit.state = Unit.State.loading;
        try
        {
            auto fn = vm.load(unit.artifact ? unit.artifact : compile(unit.source,
                    unit.id, CompileOptions(releaseProfile, limits.sourceBytes)));
            scope (exit)
                fn.release();
            auto result = fn.call!Value();
            require(!result.match!(v =>  is(typeof(v) == typeof(null))),
                    Failure.moduleLoad, "Module returned nil");
            unit.result = result;
            unit.state = Unit.State.loaded;
            ++loaded;
            return result;
        }
        catch (Exception ex)
        {
            auto script = cast(LuauException) ex;
            // The importing task ran out of time or was cancelled. That says nothing
            // about the module, so the next import starts it again.
            if (script && (script.diagnostic.kind == Failure.timeout
                    || script.diagnostic.kind == Failure.cancelled))
            {
                unit.state = Unit.State.unloaded;
                throw script;
            }
            unit.failure = Diagnostic(Failure.moduleLoad, script ? script.msg
                    : "Module initialization failed", unit.id, script
                    ? script.diagnostic.trace : "");
            unit.state = Unit.State.failed;
            ++failed;
            throw new LuauException(Failure.moduleLoad, unit.failure.message,
                    unit.id, unit.failure.trace);
        }
    }

    void addValue(string id, Table value, string projection = null)
    {
        auto retained = value.retain();
        scope (failure)
            retained.release();
        auto unit = add(id ~ ".luau", "");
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
        files["api.d.luau"] = vm.definitions;
        files["api-docs.json"] = vm.editorDocumentation(identity);
        JSONValue settings;
        settings["luau-lsp.platform.type"] = "standard";
        settings["luau-lsp.types.roblox"] = false;
        settings["luau-lsp.sourcemap.enabled"] = false;
        settings["luau-lsp.fflags.sync"] = false;
        settings["luau-lsp.fflags.enableNewSolver"] = true;
        settings["luau-lsp.types.definitionFiles"] = [identity: "api.d.luau"];
        settings["luau-lsp.types.documentationFiles"] = ["api-docs.json"];
        files[".vscode/settings.json"] = settings.toPrettyString();
        foreach (canonical, unit; index)
        {
            string path = unit.id[1 .. $];
            if (!unit.nativeExport)
                files[path] = unit.source;
            else
                files[path] = unit.projection.length ? unit.projection : vm.moduleStub(canonical);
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
