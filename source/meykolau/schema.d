module meykolau.schema;

import meykolau.compiler;
import meykolau.native : numberText, Tag;
import std.traits;
import std.json : JSONValue;
import std.sumtype : isSumType;
import std.typecons : Nullable, isTuple;
import std.algorithm : sort, min, max, canFind, filter;
import std.meta : AliasSeq, allSatisfy, anySatisfy, Filter, staticIndexOf;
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

/// Closed, by-copy structural table. All instance fields are part of the wire contract, and so is each
/// public text constant, such as `enum kind = "hit";`, which tells the variants of a `SumType` apart.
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

/// Whether a function answers through a `Completion`, its first parameter.
package(meykolau) template suspends(alias fn)
{
    static if (Parameters!fn.length)
        enum suspends = hasUDA!(Parameters!fn[0], AsyncBinding);
    else
        enum suspends = false;
}

/// The parameters that a script passes, and their defaults.
package(meykolau) alias Inputs(alias fn) = Parameters!fn[suspends!fn .. $];
/// ditto
package(meykolau) alias InputDefaults(alias fn) = ParameterDefaults!fn[suspends!fn .. $];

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

/// Text for the editor and the reference. It can have several lines.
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
            static assert(Parameters!writer.length == 1
                    && is(Plain!(Parameters!writer[0]) == Plain!(ReturnType!Member))
                    && requiredCapability!writer == requiredCapability!Member
                    && publicName!writer == publicName!Member && hasUDA!(writer,
                        Expose) && __traits(getProtection, writer) == "public",
                    "Incompatible or unexposed property setter: " ~ key);
        }
    }
    else
        alias Member = first;
}

/// What a script assigns to a field or to a property.
package(meykolau) template Written(T, string key)
{
    static if (isProperty!(Member!(T, key)))
    {
        alias pair = __traits(getOverloads, T, key);
        alias Written = Parameters!(pair[Parameters!(pair[0]).length ? 0 : 1])[0];
    }
    else
        alias Written = typeof(__traits(getMember, T, key));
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
    demand(isExportIdentifier(name), Failure.configuration, (reserved(name)
            ? "Reserved Luau keyword: " : "Invalid export name: ") ~ name);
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
    /// The definition behind the name of a `@ScriptRecord`. A function, because it can name itself.
    package(meykolau) RecordSchema function() record_;

    private void freezeCopies()
    {
        if (kind == TypeKind.map || kind == TypeKind.array)
            readOnlyIndexer = true;
        else if (kind != TypeKind.optional && kind != TypeKind.unionType)
            return;
        foreach (ref ApiType child; children)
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
        foreach (ref ApiType item; copy.children)
            item = item.snapshot(depth + 1);
        copy.fields = fields.dup;
        foreach (ref ApiField f; copy.fields)
            f.type = f.type.snapshot(depth + 1);
        return copy;
    }

    /// The Luau spelling.
    string render() const
    {
        import std.array : Appender;
        import std.format : formattedWrite;

        string[] parts;
        foreach (ref const(ApiType) child; children)
            parts ~= child.render();
        final switch (kind)
        {
        case TypeKind.primitive:
        case TypeKind.named:
            return name;
        case TypeKind.singleton:
            Appender!string quoted;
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
            foreach (ref const(ApiField) f; fields)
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
            foreach (ref const(ApiType) child; children)
                args ~= child.structured(owners);
            result["children"] = args;
        }

        if (kind == TypeKind.record)
        {
            JSONValue[] members;
            foreach (ref const(ApiField) f; fields)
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
    string description;
}

/// A `@ScriptRecord` as the declarations show it.
package(meykolau) struct RecordSchema
{
    string name, description;
    ApiField[] fields;
    /// Tells two D types of the same name apart.
    string identity;
}

/// What a D type is to a script. Conversions, declarations and messages all start from it.
package(meykolau) enum Kind
{
    unsupported,
    nothing,
    nil,
    boolean,
    number,
    text,
    bytes,
    vector,
    enumeration,
    /// A `Value`.
    any,
    union_,
    optional,
    codec,
    /// A `@ScriptValue`.
    copied,
    /// A `@ScriptClass`.
    object,
    record,
    map,
    list,
    /// A D delegate, for a Luau function.
    callable,
    signal,
    /// A `Ref`.
    handle,
    /// Several results.
    pack,
    /// A result that gives its handles away.
    transfer
}

/// The first rule that fits decides. What the host chose for a type comes before what the type is.
package(meykolau) template kindOf(T)
{
    import meykolau.vm : Ref, Value;

    static if (!is(T == Unqual!T))
        enum kindOf = .kindOf!(Unqual!T);
    else static if (hasUDA!(T, ResultTransfer))
        enum kindOf = Kind.transfer;
    else static if (hasUDA!(T, ScriptCodec))
        enum kindOf = Kind.codec;
    else static if (is(T == void))
        enum kindOf = Kind.nothing;
    else static if (is(T == typeof(null)))
        enum kindOf = Kind.nil;
    else static if (is(T == enum))
        enum kindOf = Kind.enumeration;
    else static if (is(T == bool))
        enum kindOf = Kind.boolean;
    else static if (isNumeric!T && !is(T == real))
        enum kindOf = Kind.number;
    else static if (is(T == string) || is(T == const(char)[]))
        enum kindOf = Kind.text;
    else static if (is(T == ByteString))
        enum kindOf = Kind.bytes;
    else static if (is(T == Vector))
        enum kindOf = Kind.vector;
    else static if (is(T == Value))
        enum kindOf = Kind.any;
    else static if (isSumType!T)
        enum kindOf = Kind.union_;
    else static if (is(T == Nullable!U, U))
        enum kindOf = Kind.optional;
    else static if (is(T == Ref!k, int k))
        enum kindOf = Kind.handle;
    else static if (isTuple!T)
        enum kindOf = Kind.pack;
    else static if (hasUDA!(T, ScriptRecord))
        enum kindOf = Kind.record;
    else static if (hasUDA!(T, ScriptValue))
        enum kindOf = Kind.copied;
    else static if (hasUDA!(T, EventBinding))
        enum kindOf = Kind.signal;
    else static if (is(T == class) && hasUDA!(T, ScriptClass))
        enum kindOf = Kind.object;
    else static if (isDelegate!T)
        enum kindOf = Kind.callable;
    else static if (isAssociativeArray!T)
        enum kindOf = Kind.map;
    else static if (isArray!T)
        enum kindOf = Kind.list;
    else
        enum kindOf = Kind.unsupported;
}

/// The adapter of a type with a codec, and the type that crosses in its place.
package(meykolau) alias CodecOf(T) = getUDAs!(Unqual!T, ScriptCodec)[0].codec;
/// ditto
package(meykolau) alias WireOf(T) = CodecOf!T.Wire;
/// The type inside a `Nullable`.
package(meykolau) alias OptionalOf(T) = TemplateArgsOf!(Unqual!T)[0];
/// The type of the items of a list.
package(meykolau) alias ItemOf(T) = typeof(T.init[0]);

/// The type that a conversion creates for a `T`. A new value has no other owner, so it becomes `const`
/// or `immutable` afterwards.
package(meykolau) template Plain(T)
{
    static if (!is(T == Unqual!T))
        alias Plain = .Plain!(Unqual!T);
    else static if (kindOf!T == Kind.text)
        alias Plain = string;
    else static if (kindOf!T == Kind.map)
        alias Plain = .Plain!(ValueType!T)[KeyType!T];
    else static if (kindOf!T == Kind.list && isStaticArray!T)
        alias Plain = .Plain!(ItemOf!T)[T.length];
    else static if (kindOf!T == Kind.list)
        alias Plain = .Plain!(ItemOf!T)[];
    else
        alias Plain = T;
}

/// What a declaration does with a type. A binding converts values one way. A declaration alone, which
/// the host can also write for an adapter of its own, converts nothing.
package(meykolau) enum Way
{
    declared,
    input,
    output
}

/// Why a `T` cannot go this way, or nothing if it can. `Outer` are the records around it, one of which
/// it can name.
package(meykolau) string obstacle(T, Way way, Outer...)()
{
    enum kind = kindOf!T;
    static if (staticIndexOf!(Unqual!T, Outer) >= 0)
        return null;
    else static if (kind == Kind.unsupported)
        return "Unsupported binding type: " ~ T.stringof;
    else static if (kind == Kind.transfer)
        return "Wrap the complete callback result with transfer";
    else static if (kind == Kind.signal && way == Way.input)
        return "A script cannot pass a signal";
    else static if (kind == Kind.handle || kind == Kind.object || kind == Kind.signal)
        return sharedObstacle!(T, way)();
    else static if (kind == Kind.enumeration)
        return hasAliases!T ? "Enum aliases need an explicit codec: " ~ T.stringof : null;
    else static if (kind == Kind.copied)
        return safeValue!(Unqual!T) ? null
            : "ScriptValue requires plain scalar storage: " ~ T.stringof;
    else static if (kind == Kind.codec)
        return codecObstacle!(T, way)();
    else static if (way == Way.input && (kind == Kind.record
            || kind == Kind.optional || kind == Kind.union_) && !isAssignable!(Unqual!T))
        return "A new value cannot have const parts of its own: " ~ T.stringof;
    else static if (kind == Kind.optional)
        return obstacle!(OptionalOf!T, way, Outer)();
    else static if (kind == Kind.union_)
        return unionObstacle!(T, way, Outer)();
    else static if (kind == Kind.record)
        return recordObstacle!(T, way, Outer)();
    else static if (kind == Kind.map || kind == Kind.list)
        return itemObstacle!(T, way, Outer)();
    else static if (kind == Kind.callable && way == Way.input)
        return "A function of a script lives as long as the call. Make it a parameter of its own: "
            ~ T.stringof;
    else static if (kind == Kind.callable)
        return callableObstacle!(T, way)();
    else static if (kind == Kind.pack)
        return way == Way.declared ? firstObstacle!(way,
                T.Types)() : "Several results are not one value: " ~ T.stringof;
    else
        return null;
}

private string firstObstacle(Way way, Types...)()
{
    static foreach (T; Types)
    {
        if (auto reason = obstacle!(T, way)())
            return reason;
    }
    return null;
}

/// Like `obstacle`, for everything that a function returns.
package(meykolau) string resultObstacle(T, Way way)()
{
    static if (kindOf!T == Kind.transfer)
        return resultObstacle!(T.Result, way)();
    else static if (kindOf!T == Kind.pack)
        return firstObstacle!(way, T.Types)();
    else
        return obstacle!(T, way)();
}

/// Like `obstacle`, for a whole parameter. Only that can be a function of the script.
private string parameterObstacle(T, Way way)()
{
    static if (kindOf!T == Kind.callable)
        return callableObstacle!(T, way)();
    else
        return obstacle!(T, way)();
}

/// Scripts and the host use the same instance of these, so its qualifiers cannot promise more than D
/// can keep.
private string sharedObstacle(T, Way way)()
{
    static if (is(T == immutable))
        return "Scripts share this value, so it cannot be immutable: " ~ T.stringof;
    else static if (way == Way.output && is(T == const))
        return "Scripts could change this const value: " ~ T.stringof;
    else static if (way == Way.declared && kindOf!T == Kind.handle
            && shape!T != Tag.buffer && shape!T != Tag.thread)
        return T.stringof ~ " does not say what scripts may pass or expect. Use a D delegate, an array, an"
            ~ " associative array, a @ScriptRecord or a Value, or describe the type in a Declaration for"
            ~ " registerFunction";
    else
        return null;
}

private string codecObstacle(T, Way way)()
{
    static if (!codecWire!(WireOf!T))
        return "Codec wire must contain only copied data: " ~ WireOf!T.stringof;
    else static if (way == Way.output && !is(typeof(CodecOf!T.encode(T.init)) : WireOf!T))
        return "The codec does not encode " ~ T.stringof;
    else
        return obstacle!(WireOf!T, way)();
}

private string unionObstacle(T, Way way, Outer...)()
{
    static foreach (i, A; T.Types)
    {
        static if (kindOf!A == Kind.optional)
            return "Use typeof(null) in place of a Nullable variant";
        else
        {
            if (auto reason = obstacle!(A, way, Outer)())
                return reason;
            static foreach (B; T.Types[0 .. i])
            {
                if (intersect!(DispatchType!A, DispatchType!B)())
                    return "Scripts cannot tell these variants apart: "
                        ~ B.stringof ~ ", " ~ A.stringof;
            }
        }
    }
    return null;
}

private string recordObstacle(T, Way way, Outer...)()
{
    static if (!is(T == struct) || !__traits(isPOD, T))
        return "Expected plain record storage: " ~ T.stringof;
    else
    {
        static foreach (i, name; FieldNameTuple!T)
        {
            static if (__traits(getProtection, __traits(getMember, T, name)) != "public")
                return "All ScriptRecord fields must be public: " ~ T.stringof ~ "." ~ name;
            else
            {
                if (auto reason = obstacle!(Fields!T[i], way, Outer, Unqual!T)())
                    return reason ~ ", in " ~ T.stringof ~ "." ~ name;
            }
        }
        return null;
    }
}

private string itemObstacle(T, Way way, Outer...)()
{
    static if (kindOf!T == Kind.map)
    {
        alias Item = ValueType!T;
        enum key = kindOf!(KeyType!T);
        static if (key != Kind.boolean && key != Kind.enumeration
                && !isIntegral!(KeyType!T) && !is(KeyType!T == string))
            return "Unsupported map key: " ~ KeyType!T.stringof;
    }
    else
        alias Item = ItemOf!T;

    // Nil would leave a gap. Only the lists of a record that D returns can have one.
    static if (way != Way.declared && (kindOf!Item == Kind.any
            || kindOf!Item == Kind.nil || (nullable!Item && (way == Way.input || !Outer.length))))
        return "Nil-bearing values cannot be by-copy table entries: " ~ T.stringof;
    else
        return obstacle!(Item, way, Outer)();
}

private string callableObstacle(T, Way way)()
{
    // The arguments of a function go the other way.
    enum back = way == Way.input ? Way.output : way == Way.output ? Way.input : way;
    static if (suspends!T)
        return null;
    else static if (Parameters!T.length && firstObstacle!(back, Parameters!T)().length)
        return firstObstacle!(back, Parameters!T)();
    else
        return resultObstacle!(ReturnType!T, way)();
}

/// Why scripts cannot call `fn`, with the parameter that is to blame, or nothing if they can.
/// `documented` functions have a declaration too.
package(meykolau) string signatureObstacle(alias fn, bool documented)()
{
    static if (is(fn))
        enum name = fn.stringof;
    else
        enum name = __traits(identifier, fn);

    static string either(T, Way way, alias check)()
    {
        static if (documented)
        {
            if (auto reason = check!(T, Way.declared)())
                return reason;
        }
        return check!(T, way)();
    }

    static if (variadicFunctionStyle!fn != Variadic.no)
        return name ~ ": Variadic binding needs an adapter";
    else
    {
        static foreach (i, T; Inputs!fn)
        {
            {
                enum subject = name ~ ", parameter " ~ parameterName!(fn, i) ~ ": ";
                enum storage = ParameterStorageClassTuple!fn[i + suspends!fn];
                if (storage & (
                        ParameterStorageClass.ref_ | ParameterStorageClass.out_
                        | ParameterStorageClass.lazy_))
                    return subject ~ "Unsupported parameter storage";
                if (auto reason = either!(T, Way.input, parameterObstacle)())
                    return subject ~ reason;
            }
        }

        static if (suspends!fn)
        {
            static if (!is(ReturnType!fn == void))
                return name ~ ": A suspending function answers only through its Completion";
            else
                alias Result = Parameters!fn[0].Result;
        }
        else
            alias Result = ReturnType!fn;

        static if (is(Result))
        {
            if (auto reason = either!(Result, Way.output, resultObstacle)())
                return name ~ ", result: " ~ reason;
        }
        return null;
    }
}

/// The name of an input, or its number if D knows none.
package(meykolau) template parameterName(alias fn, size_t index)
{
    import std.conv : to;

    enum identifier = ParameterIdentifierTuple!fn[index + suspends!fn];
    enum parameterName = identifier.length ? identifier : "arg" ~ to!string(index + 1);
}

private bool hasAliases(T)()
{
    foreach (i, member; EnumMembers!T)
    {
        foreach (other; EnumMembers!T[0 .. i])
        {
            if (member == other)
                return true;
        }
    }
    return false;
}

private template safeValue(T)
{
    static if (is(T == struct))
        enum safeValue = __traits(isPOD, T) && allSatisfy!(.safeValue, Fields!T);
    else static if (isStaticArray!T)
        enum safeValue = safeValue!(ItemOf!T);
    else
        enum safeValue = isIntegral!T || isFloatingPoint!T || is(T == bool) || is(T == enum);
}

package(meykolau) template codecWire(T)
{
    enum kind = kindOf!T;
    static if (kind == Kind.optional)
        enum codecWire = .codecWire!(OptionalOf!T);
    else static if (kind == Kind.map)
        enum codecWire = .codecWire!(KeyType!T) && .codecWire!(ValueType!T);
    else static if (kind == Kind.list)
        enum codecWire = .codecWire!(ItemOf!T);
    else
        enum codecWire = kind == Kind.boolean || kind == Kind.number || kind == Kind.text
            || kind == Kind.bytes || kind == Kind.vector || kind == Kind.enumeration;
}

/// The names of the text constants of a record.
package(meykolau) template Literals(T)
{
    template isLiteral(string name)
    {
        // A variable or a function has an address, and a constant has none.
        static if (__traits(compiles, {
                enum string text = __traits(getMember, T, name);
            }) && !__traits(compiles, &__traits(getMember, T, name)))
            enum isLiteral = __traits(getProtection, __traits(getMember, T, name)) == "public";
        else
            enum isLiteral = false;
    }

    alias Literals = Filter!(isLiteral, __traits(allMembers, T));
}

/// The name of a record. One of a template adds its arguments, as in `Page_string`, so that several of
/// them can be registered together.
package(meykolau) template recordName(T)
{
    static if (__traits(compiles, TemplateArgsOf!T) && TemplateArgsOf!T.length)
        enum recordName = publicName!T ~ argumentNames!(TemplateArgsOf!T)();
    else
        enum recordName = publicName!T;
}

private string argumentNames(Arguments...)()
{
    import std.ascii : isAlphaNum;
    import std.conv : to;

    static string plain(string text)
    {
        string result;
        foreach (c; text)
            result ~= isAlphaNum(c) ? c : '_';
        return result;
    }

    static string nameOf(alias Argument)()
    {
        static if (is(Argument T))
        {
            static if (kindOf!T == Kind.union_)
            {
                string[] names;
                static foreach (Variant; T.Types)
                    names ~= nameOf!Variant();
                return names.join("_or_");
            }
            else static if (is(T == typeof(null)))
                return "nil";
            else static if (is(T == Nullable!U, U))
                return "optional_" ~ nameOf!U();
            else static if (hasUDA!(T, ScriptRecord))
                return recordName!T;
            else static if (is(T == class) || is(T == struct) || is(T == enum))
                return plain(publicName!T);
            else static if (isSomeString!T)
                return plain(T.stringof);
            else static if (isAssociativeArray!T)
                return nameOf!(KeyType!T)() ~ "_to_" ~ nameOf!(ValueType!T)();
            else static if (isStaticArray!T)
                return nameOf!(typeof(T.init[0]))() ~ "_list" ~ T.length.to!string;
            else static if (isArray!T)
                return nameOf!(typeof(T.init[0]))() ~ "_list";
            else
                return plain(T.stringof);
        }
        else static if (is(typeof(Argument)) && !isSomeFunction!Argument)
        {
            static if (isNumeric!(typeof(Argument)))
                return (Argument < 0 ? "minus" : "") ~ plain((Argument < 0
                        ? -Argument : Argument).to!string);
            else
                return plain(Argument.to!string);
        }
        else
            return plain(__traits(identifier, Argument));
    }

    string result;
    static foreach (Argument; Arguments)
        result ~= "_" ~ nameOf!Argument();
    return result;
}

private RecordSchema recordSchema(T)()
{
    RecordSchema schema;
    schema.name = recordName!T;
    schema.identity = T.mangleof;
    schema.description = descriptionOf!T;

    static foreach (name; Literals!T)
    {
        schema.fields ~= ApiField(name, ApiType.literal(__traits(getMember, T,
                name)), true, descriptionOf!(__traits(getMember, T, name)));
    }

    static foreach (i, name; FieldNameTuple!T)
    {
        {
            auto field = ApiField(name, apiType!(Fields!T[i])(), true,
                    descriptionOf!(T.tupleof[i]));
            field.type.freezeCopies();
            schema.fields ~= field;
        }
    }

    return schema;
}

private template descriptionOf(alias symbol)
{
    static if (hasUDA!(symbol, Description))
        enum descriptionOf = getUDAs!(symbol, Description)[0].text;
    else
        enum string descriptionOf = null;
}

/// The Luau type that a D type maps to.
ApiType apiType(T)()
{
    enum reason = resultObstacle!(T, Way.declared)();
    static assert(!reason.length, reason);
    enum kind = kindOf!T;
    static if (!is(T == Unqual!T))
        return apiType!(Unqual!T)();
    else static if (kind == Kind.transfer)
        return apiType!(T.Result)();
    else static if (kind == Kind.nothing)
        return ApiType.init;
    else static if (kind == Kind.nil)
        return ApiType(TypeKind.primitive, "nil");
    else static if (kind == Kind.boolean)
        return ApiType(TypeKind.primitive, "boolean");
    else static if (kind == Kind.number)
        return ApiType(TypeKind.primitive, "number", null, null,
                T.stringof ~ (isIntegral!T ? ", exact safe integer" : ", finite"));
    else static if (kind == Kind.text)
        return ApiType(TypeKind.primitive, "string", null, null, "UTF-8");
    else static if (kind == Kind.bytes)
        return ApiType(TypeKind.primitive, "string", null, null, "raw bytes");
    else static if (kind == Kind.vector)
        return ApiType(TypeKind.primitive, "vector");
    else static if (kind == Kind.any)
        return ApiType(TypeKind.primitive, "unknown");
    else static if (kind == Kind.handle)
        return ApiType(TypeKind.primitive, shape!T == Tag.buffer ? "buffer" : "thread");
    else static if (kind == Kind.enumeration || kind == Kind.copied || kind == Kind.object)
        return ApiType.named(publicName!T);
    else static if (kind == Kind.record)
        return ApiType(TypeKind.named, recordName!T, record_: &recordSchema!T);
    else static if (kind == Kind.codec)
        return apiType!(WireOf!T)();
    else static if (kind == Kind.optional)
        return ApiType(TypeKind.optional, "", apiTypes!(OptionalOf!T)());
    else static if (kind == Kind.union_)
        return T.Types.length > 1 ? ApiType(TypeKind.unionType, "",
                apiTypes!(T.Types)()) : apiType!(T.Types[0])();
    else static if (kind == Kind.map)
        return ApiType(TypeKind.map, "", apiTypes!(KeyType!T, ValueType!T)());
    else static if (kind == Kind.list)
        return ApiType(TypeKind.array, "", apiTypes!(ItemOf!T)());
    else static if (kind == Kind.pack)
        return ApiType(TypeKind.pack, "", apiTypes!(T.Types)());
    else static if (kind == Kind.signal)
        return ApiType(TypeKind.generic, "Signal", apiTypes!(T.Payload)());
    else static if (kind == Kind.callable)
        return ApiType(TypeKind.functionType, "", [
        ApiType(TypeKind.pack, "", apiTypes!(Parameters!T)()),
        apiType!(ReturnType!T)()
    ]);
}

private ApiType[] apiTypes(Types...)()
{
    ApiType[] types;
    static foreach (T; Types)
        types ~= apiType!T();
    return types;
}

package(meykolau) struct ResultTransfer
{
}

/// A documentation comment, with the marker on every line of the text.
private string comment(string text, string indent = "    ")
{
    import std.string : lineSplitter;

    string result;
    foreach (string line; text.lineSplitter)
        result ~= indent ~ (line.length ? "--- " ~ line : "---") ~ "\n";
    return result;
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

    /// A function or a method that exists only at run time. Several results form a pack. Set the other
    /// fields, such as `description` or `suspends`, afterwards.
    static Declaration function_(string name, ApiType result, Parameter[] parameters...)
    {
        return Declaration(name, result, kind: MemberKind.function_, parameters: parameters.dup);
    }

    /// A property that exists only at run time.
    static Declaration property(string name, ApiType type, bool writable = false)
    {
        return Declaration(name, type, kind: MemberKind.property, writable: writable);
    }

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
        foreach (ref Declaration d; overloads)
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
        foreach (ref Parameter p; copy.parameters)
            p.type = p.type.snapshot();
        copy.overloads = overloads.dup;
        foreach (ref Declaration alt; copy.overloads)
            alt = alt.snapshot(depth + 1);
        return copy;
    }

    /// The forms that a call can take: the overloads, or this declaration alone.
    package(meykolau) size_t formCount() const
    {
        return overloads.length ? overloads.length : 1;
    }

    /// ditto
    package(meykolau) ref inout(Declaration) form(size_t index) inout return
    {
        return overloads.length ? overloads[index] : this;
    }

    /// How many values a call returns.
    package(meykolau) size_t resultCount() const
    {
        return type.kind == TypeKind.pack ? type.children.length : 1;
    }

    /// The form that fits `count` arguments, or -1. `texts` gives the text of an argument that is one. The
    /// last form that fits wins, and all of them return the same number of values.
    package(meykolau) ptrdiff_t select(size_t count, scope const(char)[]delegate(size_t) texts) const
    {
        ptrdiff_t chosen = -1;
        foreach (i; 0 .. formCount)
        {
            if (!form(i).accepts(count, texts))
                continue;
            require(chosen < 0 || form(chosen).resultCount == form(i).resultCount,
                    Failure.argument, "Ambiguous manual result arity");
            chosen = i;
        }
        return chosen;
    }

    private bool accepts(size_t count, scope const(char)[]delegate(size_t) texts) const
    {
        if (count > parameters.length)
            return false;

        foreach (i, ref const(Parameter) p; parameters)
        {
            immutable missing = i >= count;
            if (missing && !p.optional && p.type.kind != TypeKind.optional)
                return false;
            if (!missing && p.type.kind == TypeKind.singleton && texts(i) != p.type.name)
                return false;
        }
        return true;
    }

    /// Whether both are called in the same way, whatever their types are.
    private bool callsLike(const Declaration other) const
    {
        import std.algorithm : equal;

        return name == other.name && kind == other.kind && capability == other.capability
            && query == other.query && suspends == other.suspends
            && resultCount == other.resultCount && parameters.equal!((a,
                    b) => a.name == b.name && a.optional == b.optional)(other.parameters);
    }

    /// The declaration as a value of a table.
    ApiType asType()
    {
        if (!callable)
            return type;
        ApiType[] args;
        if (overloads.length)
        {
            foreach (Declaration alt; overloads)
                args ~= alt.asType();
            return ApiType(TypeKind.intersection, "", args);
        }
        foreach (Parameter p; parameters)
            args ~= p.optional && p.type.kind != TypeKind.optional
                ? ApiType(TypeKind.optional, "", [p.type]) : p.type;
        return ApiType(TypeKind.functionType, "", [
            ApiType(TypeKind.pack, "", args), type
        ]);
    }

    /// What the editor shows, as comments for the line before the declaration. Editors read the one
    /// before the first alternative, so it gathers what the others add.
    private string comments() const
    {
        const(string)[] texts = [description];
        foreach (ref const(Declaration) alt; overloads)
            if (!texts.canFind(alt.description))
                texts ~= alt.description;
        return comment(texts.filter!(text => text.length).join("\n\n"));
    }

    /// The Luau type, with `self` first if this is a method of `receiver`.
    private string spelling(string receiver = "") const
    {
        return callable ? signature(receiver) : type.render();
    }

    /// The Luau function type, with `self` first if there is a receiver.
    string signature(string receiver = "") const
    {
        if (overloads.length)
        {
            string[] choices;
            foreach (const(Declaration) alt; overloads)
                choices ~= "(" ~ alt.signature(receiver) ~ ")";
            return choices.join(" & ");
        }
        string[] parts;
        if (receiver.length)
            parts ~= "self: " ~ receiver;
        foreach (const(Parameter) p; parameters)
            parts ~= p.render();
        return "(" ~ parts.join(", ") ~ ") -> " ~ type.render();
    }
}

/// The declaration of a function.
package(meykolau) Declaration describe(alias fn)() if (isSomeFunction!fn)
{
    auto d = describeSignature!fn();
    d.name = publicName!fn;
    d.description = descriptionOf!fn;
    d.capability = requiredCapability!fn;
    d.query = hasUDA!(fn, Query);
    d.kind = isProperty!fn ? MemberKind.property : MemberKind.function_;
    return d;
}

/// The declaration of a constant of a module, or of a field.
private Declaration describeValue(alias parent, string key)()
{
    alias symbol = __traits(getMember, parent, key);
    alias T = typeof(symbol);
    enum reason = obstacle!(T, Way.declared)();
    static assert(!reason.length, key ~ ": " ~ reason);

    Declaration d;
    d.name = publicName!symbol;
    d.type = apiType!T();
    d.description = descriptionOf!symbol;
    d.capability = requiredCapability!symbol;
    return d;
}

/// The declaration of a function that has only a type.
package(meykolau) Declaration describeHandler(D)(string name, bool query)
{
    auto d = describeSignature!D();
    d.name = name;
    d.kind = MemberKind.function_;
    d.query = query;
    return d;
}

private Declaration describeSignature(alias fn)()
{
    enum reason = signatureObstacle!(fn, true)();
    static assert(!reason.length, reason);
    Declaration d;
    static if (!reason.length)
    {
        static if (suspends!fn)
            d.type = apiType!(Parameters!fn[0].Result)();
        else
            d.type = apiType!(ReturnType!fn)();
        d.suspends = suspends!fn;

        static foreach (i, T; Inputs!fn)
        {
            {
                auto parameter = Parameter(parameterName!(fn, i), apiType!T());
                static if (!is(InputDefaults!fn[i] == void))
                {
                    parameter.optional = true;
                    parameter.defaultLiteral = defaultLiteral!(T,
                            InputDefaults!fn[i], parameterName!(fn, i))();
                }
                d.parameters ~= parameter;
            }
        }
    }
    return d;
}

/// The Luau spelling of the default of the parameter `name`.
private string defaultLiteral(T, alias preset, string name)()
{
    import std.conv : to;

    enum kind = kindOf!T;
    enum value = preset;
    static if (kind == Kind.enumeration)
        return ApiType.literal(value.to!string).render();
    else static if (kind == Kind.text)
        return ApiType.literal(value).render();
    else static if (kind == Kind.boolean)
        return value.to!string;
    else static if (kind == Kind.number)
    {
        static if (isIntegral!T)
            static assert(value >= -safeInteger && value <= safeInteger,
                    "Default outside safe integer range: " ~ name);
        else
            static assert(value >= -T.max && value <= T.max, "Expected finite default: " ~ name);
        return numberText(value);
    }
    else static if (kind == Kind.codec && __traits(compiles, {
            enum wire = CodecOf!T.encode(value);
        }))
        return defaultLiteral!(WireOf!T, CodecOf!T.encode(value), name)();
    else
        static assert(false, "Unsupported default for " ~ name ~ ", use an explicit adapter");
}

package(meykolau) enum visible(alias member) = hasUDA!(member, Expose);
package(meykolau) alias Methods(T, string name) = Filter!(visible, __traits(getOverloads, T, name));

/// Whether a member is read and written without a call, through accessors.
package(meykolau) template isProperty(alias member)
{
    static if (isSomeFunction!member)
        enum isProperty = (functionAttributes!member & FunctionAttribute.property) != 0;
    else
        enum isProperty = false;
}

/// The tag of the Luau values that become a `T`.
package(meykolau) template shape(T)
{
    enum kind = kindOf!T;
    static if (kind == Kind.optional)
        enum shape = .shape!(OptionalOf!T);
    else static if (kind == Kind.codec)
        enum shape = .shape!(WireOf!T);
    else static if (kind == Kind.handle)
        enum shape = TemplateArgsOf!(Unqual!T)[0];
    else
        enum shape = shapeOf(kind);
}

private Tag shapeOf(Kind kind)
{
    switch (kind)
    {
    case Kind.nil:
        return Tag.nil;
    case Kind.boolean:
        return Tag.boolean;
    case Kind.number:
        return Tag.number;
    case Kind.text:
    case Kind.bytes:
    case Kind.enumeration:
        return Tag.string;
    case Kind.vector:
        return Tag.vector;
    case Kind.copied:
    case Kind.object:
        return Tag.userdata;
    case Kind.record:
    case Kind.map:
    case Kind.list:
        return Tag.table;
    case Kind.callable:
        return Tag.function_;
    default:
        assert(false, "This kind has no tag of its own");
    }
}

/// Whether scripts can pass nil, and leave out a last argument.
package(meykolau) template nullable(T)
{
    static if (kindOf!T == Kind.union_)
        enum nullable = staticIndexOf!(typeof(null), T.Types) >= 0;
    else
        enum nullable = kindOf!T == Kind.optional;
}

/// Whether two records have a constant of the same name and another text.
private template literalsDiffer(A, B)
{
    enum differs(string name) = staticIndexOf!(name, Literals!B) >= 0
        && __traits(getMember, A, name) != __traits(getMember, B, name);
    enum literalsDiffer = anySatisfy!(differs, Literals!A);
}

private template optional(alias fn, size_t index)
{
    enum optional = nullable!(Inputs!fn[index]) || !is(InputDefaults!fn[index] == void);
}

private size_t minimumArity(alias fn)()
{
    size_t minimum;
    static foreach (i, T; Inputs!fn)
        static if (!optional!(fn, i))
            minimum = i + 1;
    return minimum;
}

/// Whether a value can belong to both types. `DispatchType` made them.
private bool intersect(A, B)()
{
    enum a = kindOf!A, b = kindOf!B;
    static if (a == Kind.any || b == Kind.any)
        return true;
    else static if (a == Kind.union_)
    {
        bool any;
        static foreach (Variant; A.Types)
            any |= intersect!(DispatchType!Variant, B)();
        return any;
    }
    else static if (b == Kind.union_)
        return intersect!(B, A)();
    else static if (shape!A != shape!B)
        return false;
    else static if (a == Kind.enumeration && b == Kind.enumeration)
    {
        foreach (label; __traits(allMembers, A))
        {
            foreach (other; __traits(allMembers, B))
            {
                if (label == other)
                    return true;
            }
        }
        return false;
    }
    else static if (a == Kind.object && b == Kind.object)
        return is(A : B) || is(B : A);
    else static if (a == Kind.copied || b == Kind.copied)
        return is(A == B);
    else static if (a == Kind.record && b == Kind.record)
        return !literalsDiffer!(A, B);
    else
        return true;
}

/// The type that decides which overload or variant a value belongs to.
package(meykolau) template DispatchType(T)
{
    static if (kindOf!T == Kind.optional)
        alias DispatchType = .DispatchType!(OptionalOf!T);
    else static if (kindOf!T == Kind.codec)
        alias DispatchType = .DispatchType!(WireOf!T);
    else
        alias DispatchType = Plain!T;
}

private bool distinguish(alias a, alias b)()
{
    enum lo = max(minimumArity!a(), minimumArity!b());
    enum hi = min(Inputs!a.length, Inputs!b.length);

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
                    alias A = DispatchType!(Inputs!a[i]);
                    alias B = DispatchType!(Inputs!b[i]);
                    enum bothAcceptNil = optional!(a, i) && optional!(b, i);
                    static if (!intersect!(A, B)())
                        disjoint |= !bothAcceptNil;
                    else static if (kindOf!A == Kind.object && kindOf!B == Kind.object
                            && !is(A == B))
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

/// The `@Expose` functions of one name in a D module.
private template ExposedFunctions(alias api, string name)
{
    static if (__traits(compiles, __traits(getOverloads, api, name)))
        alias ExposedFunctions = Filter!(visible, __traits(getOverloads, api, name));
    else
        alias ExposedFunctions = AliasSeq!();
}

/// Whether a name of a D module is an `@Expose` type or constant.
private template isExposedSymbol(alias api, string name)
{
    static if (__traits(compiles, __traits(getAttributes, __traits(getMember, api, name))))
        enum isExposedSymbol = hasUDA!(__traits(getMember, api, name), Expose);
    else
        enum isExposedSymbol = false;
}

/// Whether one name of a D module has an `@Expose` template. D takes a template and a function of one
/// name for the same argument, so neither can be passed on.
private bool exposesTemplate(alias api, string name)()
{
    static if (__traits(compiles, __traits(getMember, api, name)))
    {
        static foreach (symbol; __traits(getOverloads, api, name, true))
        {
            static if (__traits(isTemplate, symbol))
            {
                static foreach (attribute; __traits(getAttributes, symbol))
                {
                    static if (is(attribute == Expose) || is(typeof(attribute) == Expose))
                        return true;
                }
            }
        }
    }
    return false;
}

/// Why a native module cannot publish what is `@Expose` under one name of `api`, or nothing if it can.
private string moduleObstacle(alias api, string name)()
{
    static if (exposesTemplate!(api, name)())
        return "Scripts cannot choose the arguments of a template";
    else static if (ExposedFunctions!(api, name).length)
    {
        static foreach (fn; ExposedFunctions!(api, name))
        {
            static if (symbolObstacle!(api, name, fn).length)
                return symbolObstacle!(api, name, fn);
            else static if (is(api) && !__traits(isStaticFunction, fn))
                return withoutObject;
        }
        return null;
    }
    else static if (!isExposedSymbol!(api, name))
        return null;
    else static if (is(api) && staticIndexOf!(name, FieldNameTuple!api) >= 0)
        return withoutObject;
    else static if (symbolObstacle!(api, name, __traits(getMember, api, name)).length)
        return symbolObstacle!(api, name, __traits(getMember, api, name));
    else static if (is(__traits(getMember, api, name)))
        return typeObstacle!(__traits(getMember, api, name))();
    else
        return null;
}

private enum withoutObject = "A module has no object to use it with. Make it static";

/// Like `moduleObstacle`, for what holds for functions, types and constants. D hides the attributes of
/// an alias and shows those of its target.
private template symbolObstacle(alias api, string name, alias symbol)
{
    static if (isAlias!(api, name, symbol))
        enum symbolObstacle = "An alias cannot be published. Put @Expose on " ~ __traits(identifier,
                    symbol) ~ " itself, with @ScriptName if scripts need another name";
    else static if (__traits(getVisibility, symbol) != "public")
        enum symbolObstacle = "Exposed member must be public";
    else
        enum string symbolObstacle = null;
}

/// Like `moduleObstacle`, for a type.
private string typeObstacle(T)()
{
    enum kind = kindOf!T;
    static if (kind == Kind.enumeration || kind == Kind.copied || kind == Kind.object)
        return obstacle!(T, Way.declared)();
    else static if (kind == Kind.codec)
        return "A type with a codec crosses as its wire type and needs no @Expose";
    else static if (kind == Kind.record)
        return "The signatures that use a @ScriptRecord describe it, so it needs no @Expose";
    else static if (is(T == interface))
        return "Scripts cannot use an interface. Expose a @ScriptClass that implements it";
    else
        return "Expected an enum, a @ScriptClass or a @ScriptValue";
}

private template isAlias(alias api, string name, alias symbol)
{
    import std.traits : moduleName;

    static if (__traits(identifier, symbol) != name)
        enum isAlias = true;
    else static if (is(symbol))
        enum isAlias = moduleName!symbol != moduleName!api;
    else
        enum isAlias = false;
}

private bool allPublic(symbols...)()
{
    static foreach (symbol; symbols)
    {
        static if (__traits(getProtection, symbol) != "public")
            return false;
    }
    return true;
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

private Declaration describeExport(T, string key)()
{
    alias group = ExportGroup!(T, key);
    static assert(allPublic!group, "Exported function must be public");
    enum constructs(alias fn) = hasUDA!(fn, Constructor);
    enum concrete = hasUDA!(T, ScriptValue)
        || (ownershipOf!T == Ownership.scriptOwned && !__traits(isAbstractClass, T));
    enum creates(alias fn) = key == "__ctor" || is(ReturnType!fn == T);

    static foreach (fn; group)
    {
        static assert(exportName!fn == exportName!(group[0]),
                "Inconsistent namespace overload name");
        static assert(!constructs!fn || concrete,
                "Constructor requires concrete script-owned class");
        static assert(!constructs!fn || creates!fn, "Constructor must create the registered type");
    }

    auto d = describeGroup!group();
    d.name = exportName!(group[0]);
    d.classify(constructs!(group[0]) ? MemberKind.constructor
            : MemberKind.staticMethod, publicName!T);
    return d;
}

/// The `@Expose` methods of an object that share one name and implement a member of a shape.
package(meykolau) template ShapeMember(Members, string name)
{
    static if (__traits(compiles, __traits(getOverloads, Members, name))
            && __traits(getOverloads, Members, name).length)
        alias ShapeMember = Methods!(Members, name);
    else
        alias ShapeMember = AliasSeq!();
}

/// The declaration of a member of a shape of `T`. It leaves the receiver out.
package(meykolau) Declaration describeShapeMember(T, Members, string name)()
{
    alias group = ShapeMember!(Members, name);
    static foreach (fn; group)
    {
        static assert(__traits(getProtection, fn) == "public",
                "Exposed member must be public: " ~ name);
        static assert(Inputs!fn.length && is(Unqual!(Inputs!fn[0]) == T),
                "The first parameter of a member of a shape is its " ~ T.stringof ~ ": " ~ name);
    }

    static if (isProperty!(group[0]))
    {
        enum getter = Inputs!(group[0]).length == 1 ? 0 : 1;
        static assert(group.length == __traits(getOverloads, Members, name).length && group.length <= 2
                && getter < group.length, "Incompatible or unexposed property accessors: " ~ name);
        alias read = group[getter];
        static assert(Inputs!read.length == 1 && !is(ReturnType!read == void)
                && !suspends!read, "Invalid getter: " ~ name);
        auto d = describe!read();
        static if (group.length == 2)
        {
            alias write = group[1 - getter];
            static assert(Inputs!write.length == 2
                    && is(Plain!(Inputs!write[1]) == Plain!(ReturnType!read))
                    && requiredCapability!write == requiredCapability!read
                    && publicName!write == publicName!read,
                    "Incompatible or unexposed property accessors: " ~ name);
            d.writable = true;
        }
        d.parameters = null;
        d.classify(MemberKind.property);
    }
    else
    {
        auto d = describeGroup!group();
        d.parameters = d.parameters[1 .. $];
        foreach (ref Declaration form; d.overloads)
            form.parameters = form.parameters[1 .. $];
        d.classify(MemberKind.method);
    }
    return d;
}

package(meykolau) template exportName(alias fn)
{
    static if (hasUDA!(fn, Constructor))
        enum exportName = "new";
    else
        enum exportName = publicName!fn;
}

/// A registered class or value.
package(meykolau) struct ClassSchema
{
    string name, base;
    Ownership ownership;
    Declaration[] members, operators;
    string description, capability;
    bool constructible;
}

/// The members of `T` that scripts use, by their D names. A type of the host declares them on itself or
/// on a base.
package(meykolau) template ExposedMembers(T)
{
    enum exposed(string name) = !is(MemberOwner!(T, name) == void);
    alias ExposedMembers = Filter!(exposed, __traits(allMembers, T));
}

/// Whether scripts find the member on the type and not on its objects.
package(meykolau) template isStaticMember(alias member)
{
    static if (isSomeFunction!member)
        enum isStaticMember = __traits(isStaticFunction, member);
    else
        enum isStaticMember = false;
}

private bool distinctMembers(T)()
{
    bool[string] seen;
    static foreach (name; ExposedMembers!T)
    {
        {
            alias member = Member!(MemberOwner!(T, name), name);
            if (!isStaticMember!member)
            {
                if (publicName!member in seen)
                    return false;
                seen[publicName!member] = true;
            }
        }
    }
    return true;
}

package(meykolau) ClassSchema describeClass(T)()
{
    static assert(hasUDA!(T, ScriptClass) || hasUDA!(T, ScriptValue),
            "Expected @ScriptClass or @ScriptValue");
    static assert(distinctMembers!T, "Member name collision in " ~ publicName!T);

    ClassSchema schema;
    schema.name = publicName!T;
    schema.capability = requiredCapability!T;
    schema.description = descriptionOf!T;
    schema.ownership = ownershipOf!T;
    static if (is(T == class) && BaseClassesTuple!T.length
            && hasUDA!(BaseClassesTuple!T[0], ScriptClass))
        schema.base = publicName!(BaseClassesTuple!T[0]);

    static foreach (name; ExposedMembers!T)
    {
        static if (!isStaticMember!(Member!(MemberOwner!(T, name), name)))
            schema.members ~= describeMember!(T, name)();
    }
    schema.members.sort!((a, b) => a.name < b.name);
    return schema;
}

/// Who owns the objects of a registered type.
package(meykolau) template ownershipOf(T)
{
    static if (hasUDA!(T, ScriptValue))
        enum ownershipOf = Ownership.value;
    else
        enum ownershipOf = getUDAs!(T, ScriptClass)[0].ownership;
}

private Declaration describeMember(T, string name)()
{
    alias Origin = MemberOwner!(T, name);
    alias member = Member!(Origin, name);
    static assert(__traits(getProtection, member) == "public",
            "Exposed member must be public: " ~ name);

    static if (isProperty!member)
    {
        auto d = describe!member();
        d.classify(MemberKind.property, publicName!Origin);
    }
    else static if (isSomeFunction!member)
    {
        auto d = describeGroup!(Methods!(Origin, name))();
        d.classify(MemberKind.method, publicName!Origin);
    }
    else
    {
        auto d = describeValue!(Origin, name)();
        d.classify(kindOf!(typeof(member)) == Kind.signal ? MemberKind.signal
                : MemberKind.field, publicName!Origin);
    }

    d.writable = isWritable!(T, name);
    static if (isWritable!(T, name))
    {
        enum reason = obstacle!(Written!(Origin, name), Way.input)();
        static assert(!reason.length, name ~ ": " ~ reason);
    }
    return d;
}

/// Whether scripts can assign to an exposed field or property.
package(meykolau) template isWritable(T, string name)
{
    alias Origin = MemberOwner!(T, name);
    alias member = Member!(Origin, name);
    static if (hasUDA!(T, ScriptValue))
        enum isWritable = false;
    else static if (isProperty!member)
        enum isWritable = __traits(getOverloads, Origin, name).length == 2;
    else static if (isSomeFunction!member)
        enum isWritable = false;
    else
        enum isWritable = kindOf!(typeof(member)) != Kind.signal && !hasUDA!(member,
                    ReadOnly) && is(typeof(member) == Unqual!(typeof(member)));
}

/// The declarations of one VM.
package(meykolau) struct ApiRegistry
{
    /// The signal types and `task` exist.
    bool events;
    private bool[string] capabilities;

    private ClassSchema[string] classes;
    private RecordSchema[string] records;
    private string[][string] enums;
    private Declaration[string] globals;
    private Declaration[][string] namespaces, modules;

    /// The D type behind each registered name, and the module that publishes it first.
    private TypeInfo[string] nativeTypes;
    private string[string] typeModules;

    private static immutable primitives = [
        "boolean", "number", "string", "buffer", "thread", "vector", "nil",
        "unknown", "never", "any"
    ];
    private static immutable runtimeTypes = [
        "TaskLibrary", "Task", "Connection", "SignalLibrary"
    ];
    private static immutable genericTypes = ["Signal", "SignalSource"];

    /// Describe the API of a VM with these capabilities.
    this(string[] capabilities)
    {
        foreach (name; capabilities)
            this.capabilities[name] = true;
    }

    bool permits(string name) const
    {
        return !name.length || (name in capabilities) !is null;
    }

    bool permitsType(T)() const
    {
        static if (is(T == class))
        {
            static foreach (Base; BaseClassesTuple!T)
            {
                static if (hasUDA!(Base, ScriptClass))
                {
                    if (!permits(requiredCapability!Base))
                        return false;
                }
            }
        }
        return permits(requiredCapability!T);
    }

    /// Add `task` and the signal types.
    void includeRuntime()
    {
        add(Declaration("task", ApiType.named("TaskLibrary")));
        events = true;
    }

    /// Describe an enum.
    void register(T)() if (is(T == enum))
    {
        static assert(kindOf!T != Kind.codec,
                "An enum with a codec crosses as its wire type. Do not register " ~ T.stringof);
        static assert(!obstacle!(T, Way.declared)().length, obstacle!(T, Way.declared)());
        if (!permitsType!T())
            return;

        demand(publicName!T !in enums && publicName!T !in classes && publicName!T !in records,
                Failure.configuration, "Duplicate type name " ~ publicName!T);
        enums[publicName!T] = [__traits(allMembers, T)];
        nativeTypes[publicName!T] = typeid(T);
    }

    /// Describe a class or value.
    void register(T)() if (!is(T == enum))
    {
        import std.array : array;

        if (!permitsType!T())
            return;

        auto schema = describeClass!T();
        schema.members = schema.members.filter!(m => permits(m.capability)).array;
        add(schema);
        nativeTypes[publicName!T] = typeid(T);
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

    private ApiType typeNamespace(T)()
    {
        ApiField[] fields;
        foreach (Declaration member; typeMembers!T())
            fields ~= ApiField(member.name, member.asType(), true);
        return ApiType.record(fields);
    }

    private Declaration[] typeMembers(T)() if (is(T == enum))
    {
        demand((publicName!T in enums) !is null, Failure.configuration,
                "Unregistered enum " ~ publicName!T);

        Declaration[] members;
        foreach (label; enums[publicName!T].dup.sort)
            members ~= Declaration(label, ApiType.literal(label));
        return members;
    }

    private Declaration[] typeMembers(T)() if (!is(T == enum))
    {
        ClassSchema* type = publicName!T in classes;
        demand(type !is null, Failure.configuration, "Unregistered type " ~ publicName!T);

        Declaration[] members;
        static foreach (key; __traits(derivedMembers, T))
        {
            static if (ExportGroup!(T, key).length)
            {
                if (permits(requiredCapability!(ExportGroup!(T, key)[0])))
                {
                    auto d = describeExport!(T, key)();
                    demand(!members.canFind!(member => member.name == d.name),
                            Failure.configuration, "Duplicate member " ~ publicName!T ~ "." ~ d
                                .name);
                    type.constructible |= d.kind == MemberKind.constructor;
                    members ~= d;
                }
            }
        }
        return members.sort!((a, b) => a.name < b.name).release;
    }

    /// Describe a native module and give its members to `sink`. Each source is a D module, or a class
    /// whose `@Expose` methods the module publishes. See `Runtime.registerModule`.
    void buildModule(Sink, sources...)(string id, Sink* sink)
    {
        Declaration[] members;
        static foreach (i, source; sources)
        {
            static if (is(source == class))
                describeObject!(source, i)(members, sink);
            else
                describeModule!source(id, members, sink);
        }
        addModule(id, members);
    }

    private void describeObject(T, size_t index, Sink)(ref Declaration[] members, Sink* sink)
    {
        static assert(ExposedMembers!T.length, T.stringof ~ " has no @Expose method");

        static foreach (name; ExposedMembers!T)
        {
            {
                alias Origin = MemberOwner!(T, name);
                alias member = Member!(Origin, name);
                static assert(isSomeFunction!member && !isProperty!member,
                        "A module publishes only the methods of an object: " ~ name);
                alias group = Methods!(Origin, name);
                static assert(allPublic!group, "Exposed member must be public: " ~ name);

                if (permits(requiredCapability!(group[0])))
                {
                    auto d = describeGroup!group();
                    members ~= d;
                    sink.methods!(index, name, group)(d.name);
                }
            }
        }
    }

    private void describeModule(alias api, Sink)(string id, ref Declaration[] members, Sink* sink)
    {
        static foreach (name; __traits(allMembers, api))
        {
            static if (moduleObstacle!(api, name)().length)
            {
                static assert(false, name ~ ": " ~ moduleObstacle!(api, name)());
            }
            else static if (ExposedFunctions!(api, name).length)
                describeFunctions!(ExposedFunctions!(api, name))(members, sink);
            else static if (isExposedSymbol!(api, name))
            {
                static if (is(__traits(getMember, api, name)))
                    describeType!(__traits(getMember, api, name))(id, members, sink);
                else
                    describeConstant!(api, name)(members, sink);
            }
        }
    }

    private template describeFunctions(group...)
    {
        void describeFunctions(Sink)(ref Declaration[] members, Sink* sink)
        {
            if (!permits(requiredCapability!(group[0])))
                return;

            auto d = describeGroup!group();
            members ~= d;
            sink.functions!group(d.name);
        }
    }

    private void describeType(T, Sink)(string id, ref Declaration[] members, Sink* sink)
    {
        if (!permitsType!T())
            return;

        enum name = publicName!T;
        sink.namespace!T(name);
        demand(nativeTypes[name] is typeid(T), Failure.configuration,
                "Two types share the name " ~ name);

        // Two native modules can come from one D module. The order of registration does not matter.
        if (name !in typeModules || id < typeModules[name])
            typeModules[name] = id;
        members ~= Declaration(name, typeNamespace!T());
    }

    private void describeConstant(alias api, string key, Sink)(ref Declaration[] members,
            Sink* sink)
    {
        alias symbol = __traits(getMember, api, key);
        if (!permits(requiredCapability!symbol))
            return;

        auto d = describeValue!(api, key)();
        d.type.freezeCopies();
        members ~= d;
        sink.constant(d.name, symbol);
    }

    /// See `VM.refine`.
    void refine(string type, string method, scope void delegate(ref Declaration) edit)
    {
        import std.algorithm : all, any;

        ClassSchema* owner = type in classes;
        demand(owner !is null, Failure.configuration, "Unregistered type " ~ type);
        foreach (ref Declaration member; owner.members)
        {
            if (member.name != method || !member.callable)
                continue;

            auto edited = member.snapshot();
            edit(edited);
            const Declaration[] original = member.overloads.length ? member.overloads : [
                member
            ];
            immutable compatible = edited.callsLike(member)
                && edited.overloads.all!(alt => !alt.overloads.length
                        && original.any!(d => alt.callsLike(d)));
            demand(compatible, Failure.configuration,
                    "A refinement changes only the types of " ~ method);

            admit(edited);
            member = edited.snapshot();
            return;
        }
        throw new LuauException(Failure.configuration, "Unknown method " ~ type ~ "." ~ method);
    }

    /// Describe an operator. See `VM.registerOperator`.
    void registerOperator(T, alias fn)(string name)
    {
        static assert(!suspends!fn, "Operators cannot suspend");
        static assert(hasUDA!(T, ScriptValue) && Parameters!fn.length == 2
                && is(Unqual!(Parameters!fn[0]) == T) && is(Unqual!(Parameters!fn[1]) == T),
                "Expected a binary ScriptValue adapter");
        immutable compares = ["__eq", "__lt", "__le"].canFind(name);
        demand(compares || ["__add", "__sub", "__mul", "__div"].canFind(name),
                Failure.configuration, "Unsupported operator " ~ name);
        demand(!compares || is(ReturnType!fn == bool), Failure.configuration,
                name ~ " must return bool");
        if (!permits(requiredCapability!fn))
            return;

        ClassSchema* type = publicName!T in classes;
        demand(type !is null, Failure.configuration, "Unregistered value " ~ publicName!T);
        demand(!type.operators.canFind!(op => op.name == name),
                Failure.configuration, "Duplicate operator " ~ publicName!T ~ "." ~ name);

        auto d = describe!fn();
        d.name = name;
        d.classify(MemberKind.operator, publicName!T);
        admit(d);
        type.operators ~= d;
        type.operators.sort!((a, b) => a.name < b.name);
    }

    /// Describe a function. See `VM.registerFunction`.
    void registerFunction(alias fn)(string name = publicName!(FreeFunctions!fn[0]))
    {
        alias group = FreeFunctions!fn;
        if (!permits(requiredCapability!(group[0])))
            return;

        auto d = describeGroup!group();
        d.name = name;
        add(d);
    }

    /// Describe a global value.
    void global(T)(string name)
    {
        auto type = apiType!T();
        type.freezeCopies();
        add(Declaration(name, type));
    }

    void add(Declaration d)
    {
        requireNewGlobal(d.name);
        admit(d);
        globals[d.name] = d;
    }

    void add(ClassSchema d)
    {
        demand(d.name != "HostError" && d.name !in classes && d.name !in enums
                && d.name !in records && d.name !in globals,
                Failure.configuration, "Duplicate type name " ~ d.name);
        foreach (member; d.members)
            admit(member);
        classes[d.name] = d;
    }

    void namespace(string name, Declaration[] members)
    {
        requireNewGlobal(name);
        foreach (member; members)
            admit(member);
        namespaces[name] = members;
    }

    void extendClass(string name, Declaration[] members)
    {
        foreach (member; members)
            admit(member);
        classes[name].members ~= members;
    }

    void addModule(string id, Declaration[] members)
    {
        demand(id !in modules, Failure.configuration, "Duplicate module " ~ id);
        members.sort!((a, b) => a.name < b.name);
        foreach (i, Declaration member; members)
        {
            identifier(member.name);
            demand(!i || member.name != members[i - 1].name, Failure.configuration,
                    "Duplicate export " ~ member.name ~ " in " ~ id);
            admit(member);
        }
        modules[id] = members;
    }

    /// Leave a module out of every description.
    void concealModule(string id)
    {
        modules.remove(id);
    }

    private void requireNewGlobal(string name) const
    {
        demand(name !in globals && name !in namespaces, Failure.configuration,
                "Duplicate global " ~ name);
    }

    /// Collect the records that a type names.
    private void admit(const ApiType type, uint depth = 0)
    {
        require(depth < 48, Failure.configuration, "Schema nesting limit");
        if (type.record_ && !admitRecord(type.record_(), depth))
            return;

        foreach (ref child; type.children)
            admit(child, depth + 1);
        foreach (ref const(ApiField) field; type.fields)
            admit(field.type, depth + 1);
    }

    private void admit(const Declaration declaration)
    {
        admit(declaration.type);
        if (!declaration.writeType.isNull)
            admit(declaration.writeType.get);
        foreach (ref const(Parameter) parameter; declaration.parameters)
            admit(parameter.type);
        foreach (ref alternative; declaration.overloads)
            admit(alternative);
    }

    /// Define a record once and report whether it is new.
    private bool admitRecord(RecordSchema schema, uint depth)
    {
        if (RecordSchema* existing = schema.name in records)
        {
            demand(existing.identity == schema.identity, Failure.configuration,
                    "Two records share the name " ~ schema.name);
            return false;
        }

        identifier(schema.name);
        demand(schema.name !in classes && schema.name !in enums && !builtin(schema.name),
                Failure.configuration, "Duplicate type name " ~ schema.name);
        records[schema.name] = schema;
        foreach (ref ApiField field; schema.fields)
            admit(field.type, depth + 1);
        return true;
    }

    /// Names that the declarations define by themselves.
    private static bool builtin(string name)
    {
        return name == "HostError" || primitives.canFind(name)
            || runtimeTypes.canFind(name) || genericTypes.canFind(name);
    }

    /// Check what the host described by hand. Every document does it first.
    void validate() const
    {
        foreach (ref const(ClassSchema) type; classes)
        {
            demand(!type.base.length || type.base in classes,
                    Failure.configuration, "Missing registered base " ~ type.base);
            validateAll(type.members, type.name);
            validateAll(type.operators, type.name);
        }
        foreach (ref const(RecordSchema) record; records)
            validateFields(record.fields, record.name);
        validateAll(globals.byValue);
        foreach (name, ref members; namespaces)
            validateAll(members, name);
        foreach (id, ref members; modules)
            validateAll(members, id);
    }

    /// `owner` is what the declarations belong to, or empty for globals.
    private void validateAll(Declarations)(Declarations declarations, string owner = null) const
    {
        foreach (ref d; declarations)
            validate(d, owner.length ? owner ~ "." ~ d.name : d.name);
    }

    private void validate(const Declaration d, string user, uint depth = 0) const
    {
        require(depth < 8, Failure.configuration, "Nested overload limit");
        identifier(d.name);
        validate(d.type, user);
        if (!d.writeType.isNull)
        {
            demand(d.kind == MemberKind.property && d.writable, Failure.configuration,
                    d.name ~ " has a separate setter type and is not a writable property");
            validate(d.writeType.get, user);
        }

        foreach (ref const(Parameter) p; d.parameters)
        {
            identifier(p.name);
            validate(p.type, user);
        }
        foreach (ref alternative; d.overloads)
            validate(alternative, user, depth + 1);
    }

    private void validateFields(const ApiField[] fields, string user, uint depth = 0) const
    {
        foreach (i, ref const(ApiField) field; fields)
        {
            identifier(field.name);
            foreach (ref const(ApiField) previous; fields[0 .. i])
                demand(previous.name != field.name, Failure.configuration,
                        "Duplicate record field " ~ field.name);
            validate(field.type, user, depth);
        }
    }

    /// `user` is the declaration or the record that names the type.
    private void validate(const ApiType type, string user, uint depth = 0) const
    {
        require(depth < 48, Failure.configuration, "Schema nesting limit");
        immutable arity = type.children.length;
        final switch (type.kind)
        {
        case TypeKind.named:
            demand(type.name in classes || type.name in enums
                    || type.name in records || (events && runtimeTypes.canFind(type.name)),
                    Failure.configuration, "Unregistered type " ~ type.name ~ " in " ~ user);
            goto case TypeKind.singleton;
        case TypeKind.primitive:
            demand(primitives.canFind(type.name),
                    Failure.configuration, "Unknown primitive type " ~ type.name);
            goto case TypeKind.singleton;
        case TypeKind.singleton:
            require(!arity && !type.fields.length,
                    Failure.configuration, "Unexpected type arguments");
            break;
        case TypeKind.optional:
        case TypeKind.array:
            require(arity == 1,
                    Failure.configuration, "Type needs one argument");
            break;
        case TypeKind.functionType:
            require(arity == 2 && type.children[0].kind == TypeKind.pack,
                    Failure.configuration, "Expected function parameter pack");
            break;
        case TypeKind.map:
            require(arity == 2, Failure.configuration, "Expected map key and value");
            break;
        case TypeKind.generic:
            demand(events && genericTypes.canFind(type.name),
                    Failure.configuration, "Unknown generic type " ~ type.name);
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
            validateFields(type.fields, user, depth + 1);
            break;
        }

        foreach (ref child; type.children)
            validate(child, user, depth + 1);
    }

    /// The items of a section with their names. Every document has them in this order.
    private static auto ordered(T)(const T[string] section)
    {
        import std.algorithm : map;
        import std.typecons : tuple;

        return section.keys.sort.release.map!(name => tuple(name, section[name]));
    }

    /// See `ApiView.definitions`.
    string definitions() const
    {
        validate();
        string text = "declare extern type HostError with\n    read message: string\n"
            ~ "    read code: string\nend\n";
        if (events)
            text ~= publicTypes!"signal.luau" ~ publicTypes!"task.luau";

        foreach (name, const(string)[] labels; ordered(enums))
            text ~= "export type " ~ name ~ " = \"" ~ labels.join("\" | \"") ~ "\"\n";
        foreach (name, record; ordered(records))
            text ~= recordDefinition(record);

        bool[string] visited;
        foreach (name, type; ordered(classes))
            text ~= classDefinition(name, visited);
        foreach (name, members; ordered(namespaces))
            text ~= namespaceDefinition(name, members);
        foreach (name, const(Declaration) d; ordered(globals))
            text ~= "declare " ~ name ~ ": " ~ d.spelling ~ "\n";
        return text;
    }

    private static string recordDefinition(const RecordSchema record)
    {
        string text = comment(record.description, "") ~ "export type " ~ record.name ~ " = {\n";
        foreach (ref const(ApiField) field; record.fields)
            text ~= comment(field.description) ~ "    read " ~ field.name ~ ": " ~ field.type.render()
                ~ ",\n";
        return text ~ "}\n";
    }

    /// A class with the bases that `visited` lacks. The pinned definition loader resolves a superclass at
    /// declaration time, so every base comes first.
    private string classDefinition(string name, ref bool[string] visited) const
    {
        if (name in visited)
        {
            demand(visited[name], Failure.configuration, "Cyclic class hierarchy at " ~ name);
            return null;
        }
        visited[name] = false;
        const ClassSchema type = classes[name];
        string text = type.base.length ? classDefinition(type.base, visited) : "";
        visited[name] = true;

        text ~= comment(type.description, "") ~ "declare extern type " ~ name ~ (
                type.base.length ? " extends " ~ type.base : "") ~ " with\n";
        foreach (const(Declaration) member; type.members)
            text ~= member.comments ~ memberDefinition(member, name);
        foreach (const(Declaration) op; type.operators)
            text ~= op.comments ~ "    function " ~ op.name ~ "(self, other: "
                ~ op.parameters[1].type.render() ~ "): " ~ op.type.render() ~ "\n";
        return text ~ "end\n";
    }

    /// Large function intersections exhaust the complexity budget of the definition loader.
    private enum mostAlternatives = 8;

    private static string memberDefinition(const Declaration d, string receiver)
    {
        if (d.overloads.length > mostAlternatives)
        {
            // Extern methods support repeated signatures.
            string text;
            foreach (const(Declaration) alt; d.overloads)
            {
                string[] parts = ["self"];
                foreach (const(Parameter) p; alt.parameters)
                    parts ~= p.render();
                text ~= "    function " ~ d.name ~ "(" ~ parts.join(
                        ", ") ~ "): " ~ alt.type.render() ~ "\n";
            }
            return text;
        }

        immutable symmetric = d.writable && d.writeType.isNull;
        string text = "    " ~ (symmetric ? "" : "read ") ~ d.name ~ ": " ~ d.spelling(
                receiver) ~ "\n";
        if (!d.writeType.isNull)
            text ~= "    write " ~ d.name ~ ": " ~ d.writeType.get.render() ~ "\n";
        return text;
    }

    private static string namespaceDefinition(string name, const Declaration[] members)
    {
        string split, rest;
        foreach (const(Declaration) d; members)
        {
            if (d.overloads.length <= mostAlternatives)
            {
                rest ~= d.comments ~ "    read " ~ d.name ~ ": " ~ d.signature() ~ ",\n";
                continue;
            }

            // An intersection of tables with one field each takes the place of the one of functions.
            foreach (i, const(Declaration) alt; d.overloads)
                split ~= "{\n" ~ (i
                        ? "" : d.comments) ~ "    read " ~ d.name ~ ": (" ~ alt.signature()
                    ~ ")} &\n";
        }
        return "declare " ~ name ~ ": " ~ split ~ "{\n" ~ rest ~ "}\n";
    }

    /// See `ApiView.moduleStub`.
    string moduleStub(string id) const
    {
        validate();
        auto members = id in modules;
        demand(members !is null, Failure.configuration, "Unknown native module " ~ id);

        string text = analysisHeader ~ "return (nil :: unknown) :: {\n";
        foreach (const(Declaration) d; *members)
            text ~= d.comments ~ "    read " ~ d.name ~ ": " ~ d.spelling ~ ",\n";
        return text ~ "}\n";
    }

    /// Documentation database consumed by luau-lsp --documentation. The editor reads comments of
    /// types and members, and it ignores those of globals.
    string editorDocumentation(string identity = "@host") const
    {
        validate();
        JSONValue docs = JSONValue(cast(JSONValue[string]) null);
        foreach (name, const(Declaration) d; globals)
        {
            if (d.description.length)
                docs[identity ~ "/global/" ~ name] = JSONValue(
                        ["documentation": JSONValue(d.description)]);
        }
        return docs.toPrettyString();
    }

    /// See `ApiView.json`.
    string json() const
    {
        validate();
        JSONValue[] enumNodes, recordNodes, classNodes, globalNodes, namespaceNodes, moduleNodes;
        foreach (name, const(string)[] labels; ordered(enums))
            enumNodes ~= JSONValue([
            "id": JSONValue(idOf(name)),
            "labels": JSONValue(labels.dup)
        ]);
        foreach (name, record; ordered(records))
            recordNodes ~= recordNode(record);
        foreach (name, type; ordered(classes))
            classNodes ~= classNode(type);
        foreach (name, d; ordered(globals))
            globalNodes ~= declarationNode(d, "@global");
        foreach (name, members; ordered(namespaces))
            namespaceNodes ~= JSONValue([
            "name": JSONValue(name),
            "members": declarationNodes(members, "@global/" ~ name)
        ]);
        foreach (id, members; ordered(modules))
            moduleNodes ~= JSONValue([
            "id": JSONValue(id),
            "members": declarationNodes(members, id)
        ]);

        JSONValue root;
        root["schemaVersion"] = 1;
        root["enums"] = enumNodes;
        root["records"] = recordNodes;
        root["types"] = classNodes;
        root["globals"] = globalNodes;
        root["namespaces"] = namespaceNodes;
        root["modules"] = moduleNodes;
        return root.toPrettyString() ~ "\n";
    }

    private string idOf(string type) const
    {
        return typeModules.get(type, "@global") ~ "/" ~ type;
    }

    private JSONValue recordNode(const RecordSchema record) const
    {
        JSONValue[] fields;
        foreach (ref const(ApiField) field; record.fields)
        {
            JSONValue node;
            node["name"] = field.name;
            node["type"] = field.type.render();
            node["typeRef"] = field.type.structured(typeModules);
            node["description"] = field.description;
            fields ~= node;
        }

        JSONValue node;
        node["id"] = "@global/" ~ record.name;
        node["description"] = record.description;
        node["fields"] = fields;
        return node;
    }

    private JSONValue classNode(const ClassSchema type) const
    {
        import std.conv : to;

        JSONValue node;
        node["id"] = idOf(type.name);
        node["base"] = type.base;
        node["description"] = type.description;
        node["capability"] = type.capability;
        node["constructible"] = type.constructible;
        node["ownership"] = type.ownership.to!string;
        node["members"] = declarationNodes(type.members, idOf(type.name));
        node["operators"] = declarationNodes(type.operators, idOf(type.name));
        return node;
    }

    private JSONValue declarationNodes(const Declaration[] declarations, string owner) const
    {
        JSONValue[] nodes;
        foreach (d; declarations)
            nodes ~= declarationNode(d, owner);
        return JSONValue(nodes);
    }

    private JSONValue declarationNode(const Declaration d, string owner) const
    {
        import std.conv : to;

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
        node["parameters"] = parameterNodes(d.parameters);
        node["overloads"] = declarationNodes(d.overloads, owner);
        return node;
    }

    private JSONValue parameterNodes(const Parameter[] parameters) const
    {
        JSONValue[] nodes;
        foreach (const(Parameter) p; parameters)
        {
            JSONValue node;
            node["name"] = p.name;
            node["type"] = p.type.render();
            node["typeRef"] = p.type.structured(typeModules);
            node["defaulted"] = p.optional;
            if (p.optional)
                node["defaultLiteral"] = p.defaultLiteral;
            nodes ~= node;
        }
        return JSONValue(nodes);
    }

    /// See `ApiView.markdown`.
    string markdown() const
    {
        validate();
        string text = "# Native API reference\n";
        foreach (name, type; ordered(classes))
            text ~= classReference(type);
        foreach (name, record; ordered(records))
            text ~= recordReference(record);

        text ~= "\n## Globals\n\n";
        foreach (name, d; ordered(globals))
            text ~= declarationReference(d, name);
        foreach (name, const(string)[] labels; ordered(enums))
            text ~= "- `" ~ name ~ "` · " ~ labels.join(", ") ~ "\n";
        foreach (name, members; ordered(namespaces))
        {
            foreach (const(Declaration) d; members)
                text ~= declarationReference(d, name ~ "." ~ d.name);
        }

        foreach (id, members; ordered(modules))
        {
            text ~= "\n## " ~ id ~ "\n\n";
            foreach (const(Declaration) d; members)
                text ~= declarationReference(d, d.name);
        }
        return text;
    }

    private static string classReference(const ClassSchema type)
    {
        import std.conv : to;

        string text = "\n## " ~ type.name ~ "\n\nOwnership is `" ~ type.ownership.to!string ~ "`.";
        if (type.base.length)
            text ~= " Extends `" ~ type.base ~ "`.";
        if (type.capability.length)
            text ~= " Requires `" ~ type.capability ~ "`.";
        if (type.description.length)
            text ~= " " ~ type.description;
        text ~= "\n\n";

        foreach (const(Declaration) op; type.operators)
            text ~= declarationReference(op, op.name);
        foreach (const(Declaration) d; type.members)
            text ~= declarationReference(d, d.name, type.name);
        return text;
    }

    private static string recordReference(const RecordSchema record)
    {
        string text = "\n## " ~ record.name ~ "\n\nA record.";
        if (record.description.length)
            text ~= " " ~ record.description;
        text ~= "\n\n";

        foreach (ref const(ApiField) field; record.fields)
        {
            text ~= "- `" ~ field.name ~ "` · `" ~ field.type.render() ~ "`";
            if (field.type.refinement.length)
                text ~= " Requires " ~ field.type.refinement ~ ".";
            if (field.description.length)
                text ~= " " ~ field.description;
            text ~= "\n";
        }
        return text;
    }

    private static string declarationReference(const Declaration d, string name, string receiver = "")
    {
        string text = "- `" ~ name ~ "` · `" ~ d.spelling(receiver) ~ "`";
        if (d.kind == MemberKind.field || d.kind == MemberKind.property)
            text ~= d.writable ? " (read/write)" : " (readonly)";
        if (d.suspends)
            text ~= " (suspends)";
        if (d.capability.length)
            text ~= " Requires `" ~ d.capability ~ "`.";
        if (d.description.length)
            text ~= " " ~ d.description;

        foreach (i; 0 .. d.formCount)
            text ~= refinements(d.form(i));
        return text ~ "\n";
    }

    /// What the Luau types of a function leave out.
    private static string refinements(ref const Declaration d)
    {
        string text;
        foreach (const(Parameter) p; d.parameters)
        {
            if (p.defaultLiteral.length)
                text ~= " Default for `" ~ p.name ~ "` is `" ~ p.defaultLiteral ~ "`.";
            if (p.type.refinement.length)
                text ~= " `" ~ p.name ~ "` requires " ~ p.type.refinement ~ ".";
        }
        if (d.type.refinement.length)
            text ~= " Returns " ~ d.type.refinement ~ ".";
        return text;
    }
}

/// The part of a Luau library that the editor reads.
package(meykolau) template publicTypes(string file)
{
    import std.string : indexOf;

    private enum source = import(file);
    private enum end = source.indexOf("-- End public types");
    static assert(end >= 0, "No public types in " ~ file);
    enum publicTypes = source["--!strict\n".length .. end];
}

package(meykolau) void validateManual(ref Declaration contract)
{
    demand(contract.callable, Failure.configuration,
            "Expected a function declaration: " ~ contract.name);
    foreach (ref Declaration variant; contract.overloads)
        demand(variant.callable && !variant.overloads.length && (!variant.capability.length
                || variant.capability == contract.capability), Failure.configuration,
                "The overloads of " ~ contract.name ~ " must be functions with its capability");
    demand(!contract.suspends || (contract.kind != MemberKind.operator
            && contract.kind != MemberKind.constructor), Failure.configuration,
            contract.name ~ " is an operator or a constructor and cannot suspend");
}
