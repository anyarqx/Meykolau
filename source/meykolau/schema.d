module meykolau.schema;

import meykolau.compiler;
import meykolau.native : numberText, Tag;
import std.traits;
import std.json : JSONValue;
import std.typecons : Nullable, isTuple;
import std.algorithm : sort, min, max, canFind;
import std.meta : AliasSeq, Filter;
import std.array : join;

/// A Luau `vector` with three 32-bit components.
struct Vector
{
    float x, y, z;
}

/// A Luau string of arbitrary bytes. Plain `string` parameters must be UTF-8.
struct ByteString
{
    immutable(ubyte)[] bytes;
}

/// Who decides how long a published object lives.
enum Ownership
{
    /// The host adopts the object into an `ObjectScope` or publishes it as a global.
    hostOwned,
    /// The object lives as long as a script or an `ObjectLease` holds it.
    scriptOwned,
    /// Copied on every use. Only for `@ScriptValue`.
    value
}

/// Closed, by-copy structural table. All instance fields are part of the wire contract.
struct ScriptRecord
{
}

/// Explicitly permitted inside Runtime.readOnly. This does not bypass authority.
struct Query
{
}

/// Marks a plain struct that scripts receive as an immutable copy with members.
struct ScriptValue
{
}

/// Marks a type that crosses the boundary as `Adapter.Wire`, through `encode` and `decode`.
struct ScriptCodec(Adapter)
{
    alias codec = Adapter;
}

/// Marks a class that scripts use by reference.
struct ScriptClass
{
    Ownership ownership;
}

package(meykolau) struct EventBinding
{
}

package(meykolau) struct AsyncBinding
{
}

package(meykolau) enum analysisHeader = "--!strict\n-- Meykolau analysis projection\n";

/// Makes a member or an overload part of the script API. Nothing is exposed without it.
struct Expose
{
}

/// Makes a constructor or a static factory callable as `Type.new`.
struct Constructor
{
}

/// Lets scripts read an exposed field but not write it.
struct ReadOnly
{
}

/// Replaces the D name in the script API.
struct ScriptName
{
    string name;
}

/// Text for the editor and the reference.
struct Description
{
    string text;
}

/// Hides a declaration from VMs whose `VMOptions.capabilities` lack this name.
struct Capability
{
    string name;
}

package(meykolau) template requiredCapability(alias symbol)
{
    static if (hasUDA!(symbol, Capability))
        enum requiredCapability = getUDAs!(symbol, Capability)[0].name;
    else
        enum string requiredCapability = "";
}

private template annotated(T, string name)
{
    static if (!__traits(hasMember, T, name))
        enum annotated = false;
    else static if (__traits(compiles, __traits(getOverloads, T, name))
            && __traits(getOverloads, T, name).length)
        enum annotated = Methods!(T, name).length != 0;
    else static if (__traits(compiles, __traits(getAttributes, __traits(getMember, T, name))))
        enum annotated = hasUDA!(__traits(getMember, T, name), Expose);
    else
        enum annotated = false;
}

/// Resolve inherited virtual API contracts using their original declaration.
package(meykolau) template MemberOwner(T, string name)
{
    static if (is(T == class) && BaseClassesTuple!T.length
            && !is(BaseClassesTuple!T[0] == Object)
            && !is(MemberOwner!(BaseClassesTuple!T[0], name) == void))
    {
        alias MemberOwner = MemberOwner!(BaseClassesTuple!T[0], name);
        static if (annotated!(T, name))
        {
            alias base = Member!(MemberOwner, name);
            alias actual = Member!(T, name);
            static assert(requiredCapability!base == requiredCapability!actual
                    && publicName!base == publicName!actual,
                    "Incompatible inherited binding: " ~ name);
        }
    }
    else static if (annotated!(T, name))
        alias MemberOwner = T;
    else
        alias MemberOwner = void;
}

package(meykolau) template Member(T, string key)
{
    static if (__traits(compiles, __traits(getOverloads, T, key))
            && __traits(getOverloads, T, key).length)
        alias first = Methods!(T, key)[0];
    else
        alias first = __traits(getMember, T, key);
    static if (isSomeFunction!first && (functionAttributes!first & FunctionAttribute.property))
    {
        alias pair = __traits(getOverloads, T, key);
        static assert(pair.length <= 2, "Invalid property accessor count: " ~ key);
        static if (Parameters!(pair[0]).length == 0)
            alias Member = pair[0];
        else
        {
            static assert(pair.length == 2, "Write-only property: " ~ key);
            alias Member = pair[1];
        }
        static assert(Parameters!Member.length == 0
                && !is(ReturnType!Member == void), "Invalid getter: " ~ key);
        static if (pair.length == 2)
        {
            static if (__traits(isSame, Member, pair[0]))
                alias writer = pair[1];
            else
                alias writer = pair[0];
            static assert(Parameters!writer.length == 1 && is(Parameters!writer[0] == ReturnType!Member)
                    && requiredCapability!writer == requiredCapability!Member
                    && publicName!writer == publicName!Member && hasUDA!(writer,
                        Expose) && __traits(getProtection, writer) == "public",
                    "Incompatible or unexposed property setter: " ~ key);
        }
    }
    else
        alias Member = first;
}

package(meykolau) template publicName(alias symbol)
{
    static if (hasUDA!(symbol, ScriptName))
        enum publicName = getUDAs!(symbol, ScriptName)[0].name;
    else
        enum publicName = __traits(identifier, symbol);
}

private bool reserved(string name) @safe pure
{
    return [
        "and", "break", "do", "else", "elseif", "end", "false", "for",
        "function", "if", "in", "local", "nil", "not", "or", "repeat",
        "return", "then", "true", "until", "while"
    ].canFind(name);
}

/// Whether a name can be a global or a member in Luau.
bool isExportIdentifier(string name) @safe pure
{
    import std.ascii : isAlpha, isAlphaNum;

    if (!name.length || name.length > 128 || !(isAlpha(name[0]) || name[0] == '_') || reserved(name))
        return false;
    foreach (c; name)
        if (!isAlphaNum(c) && c != '_')
            return false;
    return true;
}

package(meykolau) void identifier(string name)
{
    require(isExportIdentifier(name), Failure.configuration, reserved(name)
            ? "Reserved Luau keyword" : "Invalid export name");
}

/// Shape of an `ApiType`.
enum TypeKind
{
    pack,
    primitive,
    named,
    singleton,
    optional,
    array,
    map,
    functionType,
    generic,
    record,
    unionType,
    intersection
}

/// Host-side type tree shared by reflection, manual adapters, documentation and analysis.
struct ApiType
{
    TypeKind kind;
    /// Name of the type, or the text of a singleton.
    string name;
    /// Arguments in the order of the Luau syntax: elements, key and value, or parameters and result.
    ApiType[] children;
    /// Members of a record.
    ApiField[] fields;
    /// A constraint that Luau types cannot express, for the reference.
    string refinement;
    bool readOnlyIndexer;

    private void freezeCopies()
    {
        if (kind == TypeKind.map || kind == TypeKind.array)
            readOnlyIndexer = true;
        else if (kind != TypeKind.optional)
            return;
        foreach (ref child; children)
            child.freezeCopies();
    }

    /// A registered class, value or enum.
    static ApiType named(string name)
    {
        return ApiType(TypeKind.named, name);
    }

    /// A string literal type.
    static ApiType literal(string value)
    {
        return ApiType(TypeKind.singleton, value);
    }

    /// A closed table type.
    static ApiType record(ApiField[] fields)
    {
        ApiType result;
        result.kind = TypeKind.record;
        result.fields = fields;
        return result;
    }

    private ApiType snapshot(uint depth = 0)
    {
        require(depth < 48, Failure.configuration, "Schema nesting limit");
        ApiType copy = this;
        copy.children = children.dup;
        foreach (ref item; copy.children)
            item = item.snapshot(depth + 1);
        copy.fields = fields.dup;
        foreach (ref f; copy.fields)
            f.type = f.type.snapshot(depth + 1);
        return copy;
    }

    /// The Luau spelling.
    string render() const
    {
        import std.array : appender;
        import std.format : formattedWrite;

        string[] parts;
        foreach (ref child; children)
            parts ~= child.render();
        final switch (kind)
        {
        case TypeKind.primitive:
        case TypeKind.named:
            return name;
        case TypeKind.singleton:
            auto quoted = appender!string();
            quoted.put('"');
            foreach (c; name)
            {
                if (c == '"' || c == '\\')
                    quoted.put('\\');
                if (c < 32 || c >= 127)
                    quoted.formattedWrite("\\%03d", cast(ubyte) c);
                else
                    quoted.put(c);
            }
            quoted.put('"');
            return quoted.data;
        case TypeKind.pack:
            return "(" ~ parts.join(", ") ~ ")";
        case TypeKind.generic:
            return name ~ "<" ~ parts.join(", ") ~ ">";
        case TypeKind.optional:
            return "(" ~ parts[0] ~ ")?";
        case TypeKind.array:
            return (readOnlyIndexer ? "{read [number]: " : "{") ~ parts[0] ~ "}";
        case TypeKind.map:
            return (readOnlyIndexer ? "{read [" : "{[") ~ parts[0] ~ "]: " ~ parts[1] ~ "}";
        case TypeKind.functionType:
            return parts[0] ~ " -> " ~ parts[1];
        case TypeKind.unionType:
            return "(" ~ parts.join(" | ") ~ ")";
        case TypeKind.intersection:
            return "(" ~ parts.join(") & (") ~ ")";
        case TypeKind.record:
            foreach (ref f; fields)
                parts ~= (f.readOnly ? "read " : "") ~ f.name ~ ": " ~ f.type.render();
            return "{" ~ parts.join(", ") ~ "}";
        }
    }

    private JSONValue structured(const(string[string]) owners) const
    {
        import std.conv : to;

        JSONValue result;
        result["kind"] = kind.to!string;
        if (name.length || kind == TypeKind.singleton)
            result["name"] = name;
        if (kind == TypeKind.array || kind == TypeKind.map)
            result["readOnly"] = readOnlyIndexer;
        if (kind == TypeKind.named)
            result["id"] = owners.get(name, "@global") ~ "/" ~ name;
        if (refinement.length)
            result["refinement"] = refinement;
        if (children.length || kind == TypeKind.pack)
        {
            JSONValue[] args;
            foreach (ref child; children)
                args ~= child.structured(owners);
            result["children"] = args;
        }
        if (kind == TypeKind.record)
        {
            JSONValue[] members;
            foreach (ref f; fields)
            {
                JSONValue member;
                member["name"] = f.name;
                member["readOnly"] = f.readOnly;
                member["type"] = f.type.structured(owners);
                members ~= member;
            }
            result["fields"] = members;
        }
        return result;
    }
}

/// One member of a record type.
struct ApiField
{
    string name;
    ApiType type;
    bool readOnly;
}

package(meykolau) template codecWire(T)
{
    static if (is(T == Nullable!U, U))
        enum codecWire = codecWire!U;
    else static if (is(T == string) || is(T == ByteString) || is(T == Vector)
            || isNumeric!T || is(T == bool) || is(T == enum))
        enum codecWire = true;
    else static if (isArray!T)
        enum codecWire = codecWire!(typeof(T.init[0]));
    else static if (isAssociativeArray!T)
        enum codecWire = codecWire!(KeyType!T) && codecWire!(ValueType!T);
    else
        enum codecWire = false;
}

/// The Luau type that a D type maps to.
ApiType apiType(T, bool wholeResult = true)()
{
    static if (hasUDA!(T, ResultTransfer))
    {
        static assert(wholeResult, "Wrap the complete callback result with transfer");
        return apiType!(T.Result, false)();
    }
    else static if (is(T == void))
        return ApiType.init;
    else static if (is(T == bool))
        return ApiType(TypeKind.primitive, "boolean");
    else static if (is(T == string) || is(T == ByteString))
        return ApiType(TypeKind.primitive, "string", null, null,
                is(T == string) ? "UTF-8" : "raw bytes");
    else static if (is(T == Nullable!U, U))
        return ApiType(TypeKind.optional, "", [apiType!(U, false)()]);
    else static if (is(T == enum))
        return ApiType.named(publicName!T);
    else static if (isDelegate!T)
    {
        ApiType[] params;
        static foreach (P; Parameters!T)
            params ~= apiType!(P, false)();
        return ApiType(TypeKind.functionType, "", [
            ApiType(TypeKind.pack, "", params), apiType!(ReturnType!T)()
        ]);
    }
    else static if (hasUDA!(T, ScriptRecord))
    {
        static assert(is(T == struct) && __traits(isPOD, T), "Expected plain record storage");
        ApiField[] fields;
        static foreach (i, name; FieldNameTuple!T)
        {
            static assert(__traits(getProtection, __traits(getMember, T,
                    name)) == "public", "All ScriptRecord fields must be public");
            fields ~= ApiField(name, apiType!(Fields!T[i], false)(), true);
            fields[$ - 1].type.freezeCopies();
        }
        return ApiType.record(fields);
    }
    else static if (isAssociativeArray!T)
        return ApiType(TypeKind.map, "", [
        apiType!(KeyType!T, false)(), apiType!(ValueType!T, false)()
    ]);
    else static if (isArray!T)
        return ApiType(TypeKind.array, "", [
            apiType!(typeof(T.init[0]), false)()
    ]);
    else static if (isTuple!T)
    {
        ApiType[] members;
        static foreach (E; T.Types)
            members ~= apiType!(E, false)();
        return ApiType(TypeKind.pack, "", members);
    }
    else static if (is(T == R!k, alias R, int k))
    {
        static if (k == Tag.buffer)
            return ApiType(TypeKind.primitive, "buffer");
        else static if (k == Tag.thread)
            return ApiType(TypeKind.primitive, "thread");
        else
            static assert(false, T.stringof ~ " does not say what scripts may pass or expect. Use a D"
                    ~ " delegate, an array, an associative array or a @ScriptRecord, or describe the type"
                    ~ " in a Declaration for registerManual");
    }
    else static if (isNumeric!T && !is(T == real))
        return ApiType(TypeKind.primitive, "number", null, null, isIntegral!T
                ? T.stringof ~ ", exact safe integer" : T.stringof ~ ", finite");
    else static if (hasUDA!(T, ScriptCodec))
    {
        alias Wire = getUDAs!(T, ScriptCodec)[0].codec.Wire;
        static assert(codecWire!Wire, "Codec wire must contain only copied data");
        return apiType!(Wire, false)();
    }
    else static if (hasUDA!(T, EventBinding))
    {
        ApiType[] payload;
        static foreach (A; T.Payload)
            payload ~= apiType!(A, false)();
        return ApiType(TypeKind.generic, "Signal", payload);
    }
    else static if (hasUDA!(T, ScriptValue) || (is(T == class) && hasUDA!(T, ScriptClass)))
        return ApiType.named(publicName!T);
    else static if (is(T == Vector))
        return ApiType(TypeKind.primitive, "vector");
    else
        static assert(false, "Unsupported binding type: " ~ T.stringof);
}

package(meykolau) struct ResultTransfer
{
}

/// One parameter of a declaration.
struct Parameter
{
    string name;
    ApiType type;
    bool optional;
    /// Luau spelling of the default, for the reference.
    string defaultLiteral;

    /// `name: type`, with the marker that lets a caller omit the argument.
    package(meykolau) string render() const
    {
        return name ~ ": " ~ type.render() ~ (optional && type.kind != TypeKind.optional ? "?" : "");
    }
}

/// Role of a declaration.
enum MemberKind
{
    constant,
    field,
    property,
    signal,
    function_,
    method,
    staticMethod,
    constructor,
    operator,
    namespace
}

/// One global, member or function of the script API.
struct Declaration
{
    string name;
    /// The type of a value, or the result of a function. Several results form a pack.
    ApiType type;
    string description, capability;
    MemberKind kind;
    /// Class that introduced a member.
    string declaredBy;
    bool writable;

    /// Whether this declares a function.
    @property bool callable() const
    {
        return kind == MemberKind.function_ || kind == MemberKind.method
            || kind == MemberKind.staticMethod
            || kind == MemberKind.constructor || kind == MemberKind.operator;
    }

    private void classify(MemberKind category, string owner = "")
    {
        kind = category;
        declaredBy = owner;
        foreach (ref d; overloads)
        {
            d.kind = category;
            d.declaredBy = owner;
        }
    }

    /// The call waits for an external result.
    bool suspends;
    Parameter[] parameters;
    /// Alternatives with the same name. Then the fields above describe the first one.
    Declaration[] overloads;
    /// Type accepted by the setter, when it differs from the getter.
    Nullable!ApiType writeType;
    /// Allowed inside a decision. See `Query`.
    bool query;

    /// An independent copy, so later edits by the caller have no effect.
    Declaration snapshot(uint depth = 0)
    {
        require(depth < 8, Failure.configuration, "Nested overload limit");
        Declaration copy = this;
        copy.type = type.snapshot();
        if (!writeType.isNull)
            copy.writeType = writeType.get.snapshot();
        copy.parameters = parameters.dup;
        foreach (ref p; copy.parameters)
            p.type = p.type.snapshot();
        copy.overloads = overloads.dup;
        foreach (ref alt; copy.overloads)
            alt = alt.snapshot(depth + 1);
        return copy;
    }

    /// The declaration as a value of a table.
    ApiType asType()
    {
        if (!callable)
            return type;
        ApiType[] args;
        if (overloads.length)
        {
            foreach (alt; overloads)
                args ~= alt.asType();
            return ApiType(TypeKind.intersection, "", args);
        }
        foreach (p; parameters)
            args ~= p.optional && p.type.kind != TypeKind.optional
                ? ApiType(TypeKind.optional, "", [p.type]) : p.type;
        return ApiType(TypeKind.functionType, "", [
            ApiType(TypeKind.pack, "", args), type
        ]);
    }

    /// The Luau function type, with `self` first if there is a receiver.
    string signature(string receiver = "") const
    {
        if (overloads.length)
        {
            string[] choices;
            foreach (alt; overloads)
                choices ~= "(" ~ alt.signature(receiver) ~ ")";
            return choices.join(" & ");
        }
        string[] parts;
        if (receiver.length)
            parts ~= "self: " ~ receiver;
        foreach (p; parameters)
            parts ~= p.render();
        return "(" ~ parts.join(", ") ~ ") -> " ~ type.render();
    }
}

package(meykolau) Declaration describe(alias symbol)()
{
    import std.conv : to;

    Declaration d;
    d.name = publicName!symbol;
    static if (hasUDA!(symbol, Description))
        d.description = getUDAs!(symbol, Description)[0].text;
    d.capability = requiredCapability!symbol;
    static if (isSomeFunction!symbol)
    {
        d.type = apiType!(ReturnType!symbol)();
        d.kind = (functionAttributes!symbol & FunctionAttribute.property)
            ? MemberKind.property : MemberKind.function_;
        static foreach (i, T; Parameters!symbol)
        {
            {
                static assert(!hasUDA!(T, ResultTransfer), "Transfer is a callback result");
                enum name = ParameterIdentifierTuple!symbol[i];
                Parameter parameter = Parameter(name.length ? name
                        : "arg" ~ to!string(i + 1), apiType!(T, false)());
                static if (!is(ParameterDefaults!symbol[i] == void))
                {
                    enum value = ParameterDefaults!symbol[i];
                    parameter.optional = true;
                    static if (is(T == enum))
                        parameter.defaultLiteral = ApiType.literal(value.to!string).render();
                    else static if (is(T == string))
                        parameter.defaultLiteral = ApiType.literal(value).render();
                    else static if (is(T == bool))
                        parameter.defaultLiteral = value.to!string;
                    else static if (isIntegral!T || isFloatingPoint!T)
                    {
                        static if (isIntegral!T)
                            static assert(value >= -safeInteger && value <= safeInteger,
                                    "Default outside safe integer range");
                        static if (isFloatingPoint!T)
                        {
                            import std.math : isFinite;

                            static assert(isFinite(value), "Expected finite default");
                        }
                        parameter.defaultLiteral = numberText(value);
                    }
                    else
                        static assert(false,
                                "Unsupported default for " ~ name ~ ", use an explicit adapter");
                }
                d.parameters ~= parameter;
            }
        }
    }
    else
    {
        d.type = apiType!(Unqual!(typeof(symbol)))();
        d.writable = !hasUDA!(symbol, ReadOnly) && is(typeof(symbol) == Unqual!(typeof(symbol)));
    }
    return d;
}

package(meykolau) enum visible(alias member) = hasUDA!(member, Expose);
package(meykolau) alias Methods(T, string name) = Filter!(visible, __traits(getOverloads, T, name));

package(meykolau) template shape(T)
{
    static if (is(T == Nullable!U, U))
        enum shape = .shape!U;
    else static if (isDelegate!T)
        enum shape = Tag.function_;
    else static if (is(T == bool))
        enum shape = Tag.boolean;
    else static if (is(T == string) || is(T == ByteString) || is(T == enum))
        enum shape = Tag.string;
    else static if (isNumeric!T)
        enum shape = Tag.number;
    else static if (is(T == class) || hasUDA!(T, ScriptValue))
        enum shape = Tag.userdata;
    else static if (isArray!T || isAssociativeArray!T || hasUDA!(T, ScriptRecord))
        enum shape = Tag.table;
    else static if (is(T == R!k, alias R, int k))
        enum shape = k;
    else static if (hasUDA!(T, ScriptCodec))
        enum shape = .shape!(getUDAs!(T, ScriptCodec)[0].codec.Wire);
    else
        enum shape = Tag.vector;
}

private template nullable(T)
{
    enum nullable = is(T == Nullable!U, U);
}

private template optional(alias fn, size_t index)
{
    enum optional = nullable!(Parameters!fn[index]) || !is(ParameterDefaults!fn[index] == void);
}

private size_t minimumArity(alias fn)()
{
    size_t minimum;
    static foreach (i, T; Parameters!fn)
        static if (!optional!(fn, i))
            minimum = i + 1;
    return minimum;
}

private bool intersect(A, B)()
{
    static if (shape!A != shape!B)
        return false;
    else static if (is(A == Nullable!U, U))
        return intersect!(U, B)();
    else static if (is(B == Nullable!U, U))
        return intersect!(A, U)();
    else static if (is(A == enum) && is(B == enum))
    {
        foreach (a; __traits(allMembers, A))
            foreach (b; __traits(allMembers, B))
                if (a == b)
                    return true;
        return false;
    }
    else static if (is(A == class) && is(B == class))
        return is(A : B) || is(B : A);
    else static if (hasUDA!(A, ScriptValue) || hasUDA!(B, ScriptValue))
        return is(A == B);
    else
        return true;
}

package(meykolau) template DispatchType(T)
{
    static if (is(T == Nullable!U, U))
        alias DispatchType = DispatchType!U;
    else static if (hasUDA!(T, ScriptCodec))
        alias DispatchType = DispatchType!(getUDAs!(T, ScriptCodec)[0].codec.Wire);
    else
        alias DispatchType = T;
}

private bool distinguish(alias a, alias b)()
{
    enum lo = max(minimumArity!a(), minimumArity!b());
    enum hi = min(Parameters!a.length, Parameters!b.length);
    // At every shared arity either a required slot has disjoint domains, or
    // one candidate is strictly more specific for every accepted argument pack.
    foreach (arity; lo .. hi + 1)
    {
        bool disjoint, strict, conflicting;
        int direction;
        static foreach (i; 0 .. hi)
        {
            {
                if (i < arity)
                {
                    alias A = DispatchType!(Parameters!a[i]);
                    alias B = DispatchType!(Parameters!b[i]);
                    enum bothAcceptNil = optional!(a, i) && optional!(b, i);
                    static if (!intersect!(A, B)())
                        disjoint |= !bothAcceptNil;
                    else static if (is(A == class) && is(B == class) && !is(A == B))
                    {
                        enum preference = is(A : B) ? 1 : -1;
                        conflicting |= direction == -preference;
                        strict |= !bothAcceptNil;
                        direction = preference;
                    }
                }
            }
        }
        if (!disjoint && (!strict || conflicting))
            return false;
    }
    return true;
}

package(meykolau) template FreeFunctions(alias fn)
{
    static if (__traits(compiles, __traits(getOverloads, __traits(parent, fn),
            __traits(identifier, fn))) && __traits(getOverloads,
            __traits(parent, fn), __traits(identifier, fn)).length)
    {
        alias siblings = __traits(getOverloads, __traits(parent, fn), __traits(identifier, fn));
        static if (siblings.length == 1)
            alias FreeFunctions = siblings;
        else
        {
            alias FreeFunctions = Filter!(visible, siblings);
            static assert(FreeFunctions.length,
                    "Overloaded free functions require explicit @Expose");
        }
    }
    else
        alias FreeFunctions = AliasSeq!fn;
}

package(meykolau) Declaration describeGroup(group...)()
{
    enum name = __traits(identifier, group[0]);
    static assert(group.length > 0);
    auto declaration = describe!(group[0])();
    static if (group.length > 1)
    {
        static foreach (i, method; group)
        {
            {
                static assert(publicName!method == publicName!(group[0])
                        && requiredCapability!method == requiredCapability!(group[0]),
                        "Overloads must share a name and capability: " ~ name);
                static foreach (other; group[0 .. i])
                    static assert(distinguish!(method, other)(), "Ambiguous Luau overload: " ~ name);
                declaration.overloads ~= describe!method();
            }
        }
    }
    return declaration;
}

private template exported(alias fn)
{
    enum exported = hasUDA!(fn, Constructor) || (__traits(isStaticFunction,
                fn) && hasUDA!(fn, Expose));
}

package(meykolau) template ExportGroup(T, string member)
{
    static if (__traits(compiles, __traits(getOverloads, T, member)))
        alias ExportGroup = Filter!(exported, __traits(getOverloads, T, member));
    else
        alias ExportGroup = AliasSeq!();
}

package(meykolau) template exportName(alias fn)
{
    static if (hasUDA!(fn, Constructor))
        enum exportName = "new";
    else
        enum exportName = publicName!fn;
}

/// A registered class or value.
struct ClassSchema
{
    string name, base;
    Ownership ownership;
    Declaration[] members, operators;
    string description, capability;
    bool constructible;
}

package(meykolau) ClassSchema describeClass(T)()
{
    static assert(hasUDA!(T, ScriptClass) || hasUDA!(T, ScriptValue),
            "Expected @ScriptClass or @ScriptValue");
    enum distinct = (() {
            string[] seen;
            static foreach (key; __traits(allMembers, T))
            {
                static if (!is(MemberOwner!(T, key) == void))
                {
                    {
                        alias m = Member!(MemberOwner!(T, key), key);
                        static if (!(isSomeFunction!m && __traits(isStaticFunction, m)))
                        {
                            if (seen.canFind(publicName!m))
                                return false;
                            seen ~= publicName!m;
                        }
                    }
                }
            }
            return true;
        })();
    static assert(distinct, "Member name collision in " ~ publicName!T);
    ClassSchema schema;
    schema.name = publicName!T;
    schema.capability = requiredCapability!T;
    static if (hasUDA!(T, Description))
        schema.description = getUDAs!(T, Description)[0].text;
    static if (hasUDA!(T, ScriptValue))
        schema.ownership = Ownership.value;
    else
        schema.ownership = getUDAs!(T, ScriptClass)[0].ownership;
    static if (is(T == class) && BaseClassesTuple!T.length
            && hasUDA!(BaseClassesTuple!T[0], ScriptClass))
        schema.base = publicName!(BaseClassesTuple!T[0]);
    static foreach (name; __traits(allMembers, T))
    {
        static if (!is(MemberOwner!(T, name) == void))
        {
            {
                alias original = MemberOwner!(T, name);
                alias member = Member!(original, name);
                static assert(__traits(getProtection, member) == "public",
                        "Exposed member must be public: " ~ name);

                static if (isSomeFunction!member)
                {
                    static if (!__traits(isStaticFunction, member))
                    {
                        static if (functionAttributes!member & FunctionAttribute.property)
                            auto method = describe!member();
                        else
                            auto method = describeGroup!(Methods!(original, name))();
                        static if (functionAttributes!member & FunctionAttribute.property)
                            method.writable = __traits(getOverloads, original,
                                    name).length == 2 && !hasUDA!(T, ScriptValue);
                        method.classify(method.callable ? MemberKind.method
                                : MemberKind.property, publicName!original);
                        schema.members ~= method;
                    }
                }
                else
                {
                    Declaration field;
                    field.name = publicName!member;
                    field.declaredBy = publicName!original;
                    field.kind = hasUDA!(typeof(member), EventBinding)
                        ? MemberKind.signal : MemberKind.field;
                    field.type = apiType!(Unqual!(typeof(member)))();
                    field.capability = requiredCapability!member;
                    field.writable = !hasUDA!(typeof(member), EventBinding)
                        && !hasUDA!(T, ScriptValue) && !hasUDA!(member, ReadOnly)
                        && is(typeof(member) == Unqual!(typeof(member)));
                    static if (hasUDA!(member, Description))
                        field.description = getUDAs!(member, Description)[0].text;
                    schema.members ~= field;
                }
            }
        }
    }
    schema.members.sort!((a, b) => a.name < b.name);
    return schema;
}

/// A host can project the same declarations without constructing a VM or a class instance.
struct ApiRegistry
{
    package(meykolau) bool events;
    private bool[string] capabilities;
    /// Describe the API of a VM with these capabilities.
    this(string[] capabilities)
    {
        foreach (name; capabilities)
            this.capabilities[name] = true;
    }

    package(meykolau) bool permits(string name) const
    {
        return !name.length || (name in capabilities) !is null;
    }

    package(meykolau) bool permitsType(T)() const
    {
        static if (is(T == class))
            static foreach (Base; BaseClassesTuple!T)
                static if (hasUDA!(Base, ScriptClass))
                    if (!permits(requiredCapability!Base))
                        return false;
        return permits(requiredCapability!T);
    }

    /// Add `task` and the signal types.
    void includeRuntime()
    {
        add(Declaration("task", ApiType.named("TaskLibrary")));
        events = true;
    }

    /// Describe an asynchronous function. See `Runtime.registerAsync`.
    void registerAsync(alias fn)(string name = publicName!fn)
    {
        alias Args = Parameters!fn;
        static assert(Args.length > 0 && hasUDA!(Args[0], AsyncBinding),
                "Async binding requires a Completion");
        if (!permits(requiredCapability!fn))
            return;
        Declaration contract;
        contract.name = name;
        contract.kind = MemberKind.function_;
        contract.suspends = true;
        contract.type = apiType!(Args[0].Result)();
        contract.capability = requiredCapability!fn;
        static foreach (i, T; Args[1 .. $])
            contract.parameters ~= Parameter(ParameterIdentifierTuple!fn[i + 1],
                    apiType!T(), false);
        add(contract);
    }

    private ClassSchema[string] classes;
    private string[string] typeModules;
    private TypeInfo[string] nativeTypes;
    private Declaration[string] globals;
    private string[][string] enums;
    /// Describe an enum.
    void register(T)() if (is(T == enum))
    {
        if (!permitsType!T())
            return;
        require(publicName!T !in enums && publicName!T !in classes,
                Failure.configuration, "Duplicate enum");
        static foreach (i, value; EnumMembers!T)
            static foreach (other; EnumMembers!T[0 .. i])
                static assert(value != other, "Enum aliases need an explicit codec");
        enums[publicName!T] = [__traits(allMembers, T)];
        nativeTypes[publicName!T] = typeid(T);
    }

    private Declaration[][string] namespaces, modules;

    package(meykolau) void addModule(string id, Declaration[] members)
    {
        require(id !in modules, Failure.configuration, "Duplicate module");
        members.sort!((a, b) => a.name < b.name);
        foreach (i, member; members)
        {
            identifier(member.name);
            if (i)
                require(member.name != members[i - 1].name,
                        Failure.configuration, "Duplicate native export");
        }
        modules[id] = members;
    }

    /// See `VM.moduleStub`.
    string moduleStub(string id) const
    {
        validate();
        require((id in modules) !is null, Failure.configuration, "Unknown native module");
        string text = analysisHeader ~ "return (nil :: unknown) :: {\n";
        foreach (d; modules[id])
            text ~= "    read " ~ d.name ~ ": " ~ (d.callable
                    ? d.signature() : d.type.render()) ~ ",\n";
        return text ~ "}\n";
    }

    /// Describe a class or value.
    void register(T)() if (!is(T == enum))
    {
        import std.algorithm : filter;
        import std.array : array;

        if (!permitsType!T())
            return;
        auto d = describeClass!T();
        d.members = d.members.filter!(m => permits(m.capability)).array;
        add(d);
        nativeTypes[publicName!T] = typeid(T);
    }

    private Declaration[] typeMembers(T)()
    {
        Declaration[] members;
        static if (is(T == enum))
        {
            require((publicName!T in enums) !is null, Failure.configuration, "Unregistered enum");
            foreach (label; enums[publicName!T])
                members ~= Declaration(label, ApiType.literal(label));
        }
        else
        {
            require((publicName!T in classes) !is null, Failure.configuration, "Unregistered type");
            static foreach (key; __traits(derivedMembers, T))
            {
                {
                    alias group = ExportGroup!(T, key);
                    static if (group.length)
                    {
                        static foreach (fn; group)
                        {
                            static assert(__traits(getProtection, fn) == "public",
                                    "Exported function must be public");
                            static assert(exportName!fn == exportName!(group[0]),
                                    "Inconsistent namespace overload name");
                            static if (hasUDA!(fn, Constructor))
                            {
                                static assert(hasUDA!(T, ScriptValue) || (getUDAs!(T,
                                        ScriptClass)[0].ownership == Ownership.scriptOwned
                                        && !__traits(isAbstractClass, T)),
                                        "Constructor requires concrete script-owned class");
                                static assert(key == "__ctor" || (__traits(isStaticFunction,
                                        fn) && is(ReturnType!fn == T)),
                                        "Constructor must create the registered type");
                            }
                        }
                        if (permits(requiredCapability!(group[0])))
                        {
                            auto d = describeGroup!group();
                            d.name = exportName!(group[0]);
                            d.classify(hasUDA!(group[0], Constructor)
                                    ? MemberKind.constructor
                                    : MemberKind.staticMethod, publicName!T);
                            if (d.kind == MemberKind.constructor)
                                classes[publicName!T].constructible = true;
                            foreach (member; members)
                                require(member.name != d.name, Failure.configuration,
                                        "Duplicate namespace member");
                            members ~= d;
                        }
                    }
                }
            }
        }
        return members.sort!((a, b) => a.name < b.name).release;
    }

    private ApiType typeNamespace(T)()
    {
        ApiField[] fields;
        foreach (member; typeMembers!T())
            fields ~= ApiField(member.name, member.asType(), true);
        return ApiType.record(fields);
    }

    /// Describe a type namespace. See `VM.exportType`.
    void exportType(T)(string name = publicName!T)
    {
        identifier(name);
        if (!permitsType!T())
            return;
        static if (is(T == enum))
            add(Declaration(name, typeNamespace!T()));
        else
            namespace(name, typeMembers!T());
    }

    /// Reflection works without a VM. A live Runtime supplies the binding sink.
    void registerModule(alias api)(string id)
    {
        buildModule!(api, void)(id, null);
    }

    package(meykolau) void buildModule(alias api, Sink)(string id, Sink* sink)
    {
        Declaration[] members;
        static foreach (name; __traits(allMembers, api))
        {
            {
                static if (__traits(compiles, __traits(getOverloads, api,
                        name)) && __traits(getOverloads, api, name).length)
                {
                    alias group = Filter!(visible, __traits(getOverloads, api, name));
                    static if (group.length)
                    {
                        static foreach (fn; group)
                            static assert(__traits(getProtection, fn) == "public",
                                    "Native module member must be public");
                        if (permits(requiredCapability!(group[0])))
                        {
                            auto d = describeGroup!group();
                            members ~= d;
                            static if (!is(Sink == void))
                                sink.functions!group(d.name);
                        }
                    }
                }
                else static if (__traits(compiles, __traits(getAttributes, __traits(getMember,
                        api, name))) && hasUDA!(__traits(getMember, api, name), Expose))
                {
                    alias symbol = __traits(getMember, api, name);
                    static assert(__traits(getProtection, symbol) == "public",
                            "Native module member must be public");
                    enum key = publicName!symbol;
                    static if (is(symbol))
                    {
                        if (permitsType!symbol())
                        {
                            static if (!is(Sink == void))
                                sink.namespace!symbol(key);
                            else if (key !in nativeTypes)
                                register!symbol();
                            require(nativeTypes[key] is typeid(symbol),
                                    Failure.configuration, "Conflicting native type name");
                            // A re-export keeps a deterministic primary module even if registered first.
                            if (key !in typeModules || id < typeModules[key])
                                typeModules[key] = id;
                            members ~= Declaration(key, typeNamespace!symbol());
                        }
                    }
                    else if (permits(requiredCapability!symbol))
                    {
                        auto d = describe!symbol();
                        d.writable = false;
                        d.type.freezeCopies();
                        members ~= d;
                        static if (!is(Sink == void))
                            sink.constant(key, symbol);
                    }
                }
            }
        }
        addModule(id, members);
    }

    /// Describe an operator. See `VM.registerOperator`.
    void registerOperator(T, alias fn)(string name)
    {
        static assert(hasUDA!(T, ScriptValue) && Parameters!fn.length == 2
                && is(Parameters!fn[0] == T) && is(Parameters!fn[1] == T),
                "Expected a binary ScriptValue adapter");
        require(["__add", "__sub", "__mul", "__div", "__eq", "__lt",
            "__le"].canFind(name), Failure.configuration, "Unsupported value operator");
        if (["__eq", "__lt", "__le"].canFind(name))
            require(is(ReturnType!fn == bool), Failure.configuration,
                    "Comparison must return bool");
        if (!permits(requiredCapability!fn))
            return;
        auto type = publicName!T in classes;
        require(type !is null, Failure.configuration, "Unregistered value");
        foreach (op; type.operators)
            require(op.name != name, Failure.configuration, "Duplicate operator");
        auto d = describe!fn();
        d.name = name;
        d.classify(MemberKind.operator, publicName!T);
        type.operators ~= d;
        type.operators.sort!((a, b) => a.name < b.name);
    }

    /// Describe a function. See `VM.registerFunction`.
    void registerFunction(alias fn)(string name = publicName!(FreeFunctions!fn[0]))
    {
        alias group = FreeFunctions!fn;
        if (!permits(requiredCapability!(group[0])))
            return;
        auto decl = describeGroup!group();
        decl.name = name;
        add(decl);
    }

    /// Describe a manual binding. See `VM.registerManual`.
    void registerManual(Declaration contract)
    {
        validateManual(contract);
        if (permits(contract.capability))
            add(contract.snapshot());
    }

    /// Describe a global value.
    void global(T)(string name)
    {
        auto type = apiType!T();
        type.freezeCopies();
        add(Declaration(name, type));
    }

    package(meykolau) void namespace(string name, Declaration[] members)
    {
        require(name !in globals && name !in namespaces, Failure.configuration,
                "Duplicate namespace");
        namespaces[name] = members;
    }

    package(meykolau) void add(Declaration d)
    {
        require(d.name !in globals && d.name !in namespaces,
                Failure.configuration, "Duplicate declaration");
        globals[d.name] = d;
    }

    package(meykolau) void extendClass(string name, Declaration[] members)
    {
        classes[name].members ~= members;
    }

    package(meykolau) void add(ClassSchema d)
    {
        require(d.name !in classes && d.name !in enums && d.name !in globals,
                Failure.configuration, "Duplicate type name");
        classes[d.name] = d;
    }

    package(meykolau) void validate() const
    {
        void inspectType(const ApiType t, uint depth)
        {
            require(depth < 48, Failure.configuration, "Schema nesting limit");
            auto arity = t.children.length;
            final switch (t.kind)
            {
            case TypeKind.named:
                require(t.name in classes || t.name in enums || (events
                        && [
                            "TaskLibrary", "Task", "Connection", "SignalLibrary"
                ].canFind(t.name)), Failure.configuration, "Unregistered signature type " ~ t.name);
                goto case TypeKind.singleton;
            case TypeKind.primitive:
                require([
                    "boolean", "number", "string", "buffer", "thread",
                    "vector", "nil", "unknown", "never"
                ].canFind(t.name), Failure.configuration, "Unknown primitive type");
                goto case TypeKind.singleton;
            case TypeKind.singleton:
                require(arity == 0 && !t.fields.length,
                        Failure.configuration, "Unexpected type arguments");
                break;
            case TypeKind.optional:
            case TypeKind.array:
                require(arity == 1,
                        Failure.configuration, "Type needs one argument");
                break;
            case TypeKind.functionType:
                require(arity == 2 && t.children[0].kind == TypeKind.pack,
                        Failure.configuration, "Expected function parameter pack");
                break;
            case TypeKind.map:
                require(arity == 2, Failure.configuration,
                        "Expected map key and value");
                break;
            case TypeKind.generic:
                require(events && ["Signal",
                    "SignalSource"].canFind(t.name), Failure.configuration,
                        "Unknown generic type");
                break;
            case TypeKind.unionType:
            case TypeKind.intersection:
                require(arity >= 2,
                        Failure.configuration, "Expected at least two alternatives");
                break;
            case TypeKind.pack:
                break;
            case TypeKind.record:
                require(!arity, Failure.configuration,
                        "Unexpected record type arguments");
                foreach (i, ref field; t.fields)
                {
                    identifier(field.name);
                    foreach (ref previous; t.fields[0 .. i])
                        require(previous.name != field.name,
                                Failure.configuration, "Duplicate record field");
                    inspectType(field.type, depth + 1);
                }
                break;
            }
            foreach (ref child; t.children)
                inspectType(child, depth + 1);
        }

        void inspect(const Declaration d, uint depth)
        {
            require(depth < 8, Failure.configuration, "Nested overload limit");
            identifier(d.name);
            inspectType(d.type, 0);
            if (!d.writeType.isNull)
            {
                require(d.kind == MemberKind.property && d.writable,
                        Failure.configuration, "Unexpected separate setter type");
                inspectType(d.writeType.get, 0);
            }
            foreach (ref p; d.parameters)
            {
                identifier(p.name);
                inspectType(p.type, 0);
            }
            foreach (ref alt; d.overloads)
                inspect(alt, depth + 1);
        }

        foreach (ref type; classes)
        {
            if (type.base.length && type.base !in classes)
                throw new LuauException(Failure.configuration,
                        "Missing registered base " ~ type.base);
            foreach (ref d; type.members)
                inspect(d, 0);
            foreach (ref d; type.operators)
                inspect(d, 0);
        }
        foreach (ref d; globals)
            inspect(d, 0);
        foreach (ref members; namespaces)
            foreach (ref d; members)
                inspect(d, 0);
        foreach (ref members; modules)
            foreach (ref d; members)
                inspect(d, 0);
    }

    /// See `VM.definitions`.
    string definitions() const
    {
        validate();
        string text;
        if (events)
        {
            import std.string : indexOf;

            static foreach (file; ["signal.luau", "task.luau"])
            {
                {
                    enum source = import(file);
                    enum end = source.indexOf("-- End public types");
                    static assert(end >= 0);
                    text ~= source["--!strict\n".length .. end];
                }
            }
        }
        foreach (key; enums.keys.sort)
        {
            string[] labels;
            foreach (label; enums[key])
                labels ~= "\"" ~ label ~ "\"";
            text ~= "export type " ~ key ~ " = " ~ labels.join(" | ") ~ "\n";
        }
        // The pinned definition loader resolves a superclass at declaration time.
        // Keep lexical order among independent types and emit every base first.
        bool[string] emitted, visiting;
        void emitClass(string key)
        {
            if (key in emitted)
                return;
            require(key !in visiting, Failure.configuration, "Cyclic class hierarchy");
            visiting[key] = true;
            auto base = classes[key].base;
            if (base.length)
                emitClass(base);
            emitted[key] = true;
            text ~= "declare extern type " ~ key ~ (classes[key].base.length
                    ? " extends " ~ classes[key].base : "") ~ " with\n";
            foreach (m; classes[key].members)
            {
                // Large function intersections exhaust the definition loader's
                // complexity budget. Extern methods support repeated signatures.
                if (m.overloads.length > 8)
                {
                    foreach (alt; m.overloads)
                    {
                        string[] args = ["self"];
                        foreach (p; alt.parameters)
                            args ~= p.render();
                        text ~= "    function " ~ m.name ~ "(" ~ args.join(
                                ", ") ~ "): " ~ alt.type.render() ~ "\n";
                    }
                    continue;
                }
                text ~= "    " ~ (m.writable && m.writeType.isNull
                        ? "" : "read ") ~ m.name ~ ": " ~ (m.callable
                        ? m.signature(key) : m.type.render()) ~ "\n";
                if (!m.writeType.isNull)
                    text ~= "    write " ~ m.name ~ ": " ~ m.writeType.get.render() ~ "\n";
            }
            foreach (op; classes[key].operators)
                text ~= "    function " ~ op.name ~ "(self, other: " ~ op.parameters[1].type.render()
                    ~ "): " ~ op.type.render() ~ "\n";
            text ~= "end\n";
        }

        foreach (key; classes.keys.sort)
            emitClass(key);
        foreach (key; namespaces.keys.sort)
        {
            text ~= "declare " ~ key ~ ": ";
            // The pinned definition loader rejects a nine-way callable intersection
            // for the nominal cast factory. Intersect readonly table fields instead.
            foreach (d; namespaces[key])
                if (d.overloads.length > 8)
                    foreach (alt; d.overloads)
                        text ~= "{read " ~ d.name ~ ": (" ~ alt.signature() ~ ")} &\n";
            text ~= "{\n";
            foreach (d; namespaces[key])
                if (d.overloads.length <= 8)
                    text ~= "    read " ~ d.name ~ ": " ~ d.signature() ~ ",\n";
            text ~= "}\n";
        }
        foreach (key; globals.keys.sort)
        {
            auto d = globals[key];
            text ~= "declare " ~ key ~ ": " ~ (d.callable ? d.signature() : d.type.render()) ~ "\n";
        }
        return text;
    }

    /// See `VM.dumpApi`.
    string json() const
    {
        import std.conv : to;

        validate();

        JSONValue entry(const Declaration d, string owner)
        {
            JSONValue node;
            node["name"] = d.name;
            node["id"] = owner ~ "/" ~ d.name;
            node["kind"] = d.kind == MemberKind.function_ ? "function" : d.kind.to!string;
            if (d.declaredBy.length)
                node["declaredBy"] = d.declaredBy;
            node["type"] = d.type.render();
            node["typeRef"] = d.type.structured(typeModules);
            if (!d.writeType.isNull)
                node["writeTypeRef"] = d.writeType.get.structured(typeModules);
            node["callable"] = d.callable;
            node["writable"] = d.writable;
            node["suspends"] = d.suspends;
            node["description"] = d.description;
            node["capability"] = d.capability;
            JSONValue[] parameters;
            foreach (p; d.parameters)
            {
                JSONValue param;
                param["name"] = p.name;
                param["type"] = p.type.render();
                param["typeRef"] = p.type.structured(typeModules);
                param["defaulted"] = p.optional;
                if (p.optional)
                    param["defaultLiteral"] = p.defaultLiteral;
                parameters ~= param;
            }
            node["parameters"] = parameters;
            JSONValue[] overloads;
            foreach (alt; d.overloads)
                overloads ~= entry(alt, owner);
            node["overloads"] = overloads;
            return node;
        }

        JSONValue root;
        root["schemaVersion"] = 1;
        JSONValue[] types, functions, exports;
        foreach (key; classes.keys.sort)
        {
            auto c = classes[key];
            JSONValue obj;
            auto typeId = typeModules.get(key, "@global") ~ "/" ~ key;
            obj["id"] = typeId;
            obj["base"] = c.base;
            obj["description"] = c.description;
            obj["capability"] = c.capability;
            obj["constructible"] = c.constructible;
            obj["ownership"] = c.ownership.to!string;
            JSONValue[] members;
            foreach (member; c.members)
                members ~= entry(member, typeId);
            obj["members"] = members;
            JSONValue[] operators;
            foreach (op; c.operators)
                operators ~= entry(op, typeId);
            obj["operators"] = operators;
            types ~= obj;
        }
        foreach (key; globals.keys.sort)
            functions ~= entry(globals[key], "@global");
        foreach (key; namespaces.keys.sort)
        {
            JSONValue obj;
            obj["name"] = key;
            JSONValue[] members;
            foreach (d; namespaces[key])
                members ~= entry(d, "@global/" ~ key);
            obj["members"] = members;
            exports ~= obj;
        }
        JSONValue[] enumerations;
        foreach (key; enums.keys.sort)
        {
            JSONValue set;
            set["id"] = typeModules.get(key, "@global") ~ "/" ~ key;
            set["labels"] = enums[key].dup;
            enumerations ~= set;
        }
        root["enums"] = enumerations;
        root["types"] = types;
        root["globals"] = functions;
        root["namespaces"] = exports;
        JSONValue[] moduleData;
        foreach (id; modules.keys.sort)
        {
            JSONValue m;
            m["id"] = id;
            JSONValue[] declarations;
            foreach (d; modules[id])
                declarations ~= entry(d, id);
            m["members"] = declarations;
            moduleData ~= m;
        }
        root["modules"] = moduleData;
        return root.toPrettyString() ~ "\n";
    }

    /// Documentation database consumed by luau-lsp --documentation.
    string editorDocumentation(string identity = "@host") const
    {
        validate();
        JSONValue docs = JSONValue(cast(JSONValue[string]) null);
        void put(string key, string prose)
        {
            if (prose.length)
                docs[key] = JSONValue(["documentation": JSONValue(prose)]);
        }

        foreach (name, type; classes)
        {
            auto root = identity ~ "/globaltype/" ~ name;
            put(root, type.description);
            foreach (member; type.members)
                put(root ~ "." ~ member.name, member.description);
        }
        foreach (name, d; globals)
            put(identity ~ "/global/" ~ name, d.description);
        foreach (name, members; namespaces)
            foreach (d; members)
                put(identity ~ "/global/" ~ name ~ "." ~ d.name, d.description);
        return docs.toPrettyString();
    }

    /// See `VM.reference`.
    string markdown() const
    {
        import std.conv : to;

        validate();
        static string row(const Declaration d, string name, string receiver = "")
        {
            string text = "- `" ~ name ~ "` · `" ~ (d.callable
                    ? d.signature(receiver) : d.type.render()) ~ "`";
            if (d.kind == MemberKind.field || d.kind == MemberKind.property)
                text ~= d.writable ? " (read/write)" : " (readonly)";
            if (d.suspends)
                text ~= " (suspends)";
            if (d.capability.length)
                text ~= " Requires `" ~ d.capability ~ "`.";
            if (d.description.length)
                text ~= " " ~ d.description;
            void refinements(const Declaration member)
            {
                foreach (p; member.parameters)
                {
                    if (p.defaultLiteral.length)
                        text ~= " Default for `" ~ p.name ~ "` is `" ~ p.defaultLiteral ~ "`.";
                    if (p.type.refinement.length)
                        text ~= " `" ~ p.name ~ "` requires " ~ p.type.refinement ~ ".";
                }
                if (member.type.refinement.length)
                    text ~= " Returns " ~ member.type.refinement ~ ".";
            }

            if (d.overloads.length)
                foreach (alt; d.overloads)
                    refinements(alt);
            else
                refinements(d);
            return text ~ "\n";
        }

        string text = "# Native API reference\n";
        foreach (key; classes.keys.sort)
        {
            text ~= "\n## " ~ key ~ "\n\n";
            auto type = classes[key];
            text ~= "Ownership is `" ~ type.ownership.to!string ~ "`.";
            if (type.base.length)
                text ~= " Extends `" ~ type.base ~ "`.";
            if (type.capability.length)
                text ~= " Requires `" ~ type.capability ~ "`.";
            if (type.description.length)
                text ~= " " ~ type.description;
            text ~= "\n\n";
            foreach (op; type.operators)
                text ~= row(op, op.name);
            foreach (d; type.members)
                text ~= row(d, d.name, key);
        }
        text ~= "\n## Globals\n\n";
        foreach (key; globals.keys.sort)
            text ~= row(globals[key], key);
        foreach (key; enums.keys.sort)
            text ~= "- `" ~ key ~ "` · " ~ enums[key].join(", ") ~ "\n";
        foreach (key; namespaces.keys.sort)
            foreach (d; namespaces[key])
                text ~= row(d, key ~ "." ~ d.name);
        foreach (id; modules.keys.sort)
        {
            text ~= "\n## " ~ id ~ "\n\n";
            foreach (d; modules[id])
                text ~= row(d, d.name);
        }
        return text;
    }
}

package(meykolau) void validateManual(ref Declaration contract)
{
    require(contract.callable, Failure.configuration, "Expected callable manual contract");
    foreach (ref variant; contract.overloads)
        require(variant.callable && !variant.overloads.length && (!variant.capability.length
                || variant.capability == contract.capability), Failure.configuration,
                "Manual alternatives must inherit the group capability");
}
