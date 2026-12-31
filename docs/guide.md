# Guide

How to use Meykolau, by task. The [README](../README.md) covers installation and the [status of the project](../README.md#project-status), and [Security](security.md) the guarantees.

| Topic | Sections |
| --- | --- |
| Basics | [VM and values](#vm-and-values) · [Bind D to Luau](#bind-d-to-luau) · [Shapes](#shapes) |
| Scripts that run over time | [Runtime and tasks](#runtime-and-tasks) · [Ownership](#ownership) · [Signals](#signals) · [Work outside the VM](#work-outside-the-vm) |
| Projects | [Modules and projects](#modules-and-projects) · [JSON](#json) · [Editors and the command line](#editors-and-the-command-line) |
| Control | [Errors that scripts can tell apart](#errors-that-scripts-can-tell-apart) · [Decisions without side effects](#decisions-without-side-effects) · [Limits, output and failures](#limits-output-and-failures) · [Rate limiting](#rate-limiting) |

## VM and values

A `VM` belongs to the thread that created it. Register everything before the first load, which seals the configuration, and call `close` at the end.

```d
auto vm = new VM;
scope(exit) vm.close();
auto chunk = compile(source, "@project/rules.luau"); // no VM state, share it between VMs and threads
auto rules = vm.load(chunk);                         // an environment of its own
scope(exit) rules.release();
auto total = rules.call!int(3, "gold");
```

A thread that compiles or runs scripts needs a stack of at least 2 MB, because a deeply nested script can use about 1 MB and an overflow ends the process. The threads of a program that DUB links have 8 MB by default, also on Windows. If you link another way, use a `Fiber` or give a thread a size of its own, make sure that the stack has those 2 MB, as in `new Thread(&work, 2 << 20)`.

`vm.execute!T(source, name)` compiles, loads and calls once. Each load has its own globals over the shared read-only base.

`Table`, `Function`, `Buffer`, `Coroutine` and `OpaqueUserdata` are handles. Copies of a handle share one retention, so `release` expires all of them. Use `retain()` for an independent one, `vm.referenceScope()` to release several together, and `Value` for a value of any type.

A host function that returns a fresh handle gives it away with `transfer`.

```d
vm.registerFunction("allocateBytes", (uint n) => transfer(vm.newBuffer(n)));
```

Without it the host keeps the retention that it returned. `transfer` applies to the whole result, including nullable handles, arrays, maps, dynamic values and multiple returns, and expires every alias. For mixed ownership, `retain()` the borrowed part first. A handle that belongs to a scope or to another VM is refused and stays with its owner.

## Bind D to Luau

| Goal | Use |
| --- | --- |
| A function | `vm.registerFunction!name()`. Its global has the name of the declaration, or the one in `@ScriptName`, or the argument |
| A closure or a function pointer | `vm.registerFunction("name", dg)` |
| A module of functions | `runtime.registerModule`, for [a D module or for objects](#modules-and-projects) |
| A class | `@ScriptClass(...)` on the type, `@Expose` on each member, `vm.register!T()` |
| Several script types over one class | [`vm.registerShape`](#shapes) |
| Constructors and static functions | `@Constructor` and `vm.exportType!T()` |
| An immutable value | `@ScriptValue` on a struct of plain scalars, and `vm.registerOperator` for its operators |
| A table copied by value | `@ScriptRecord` on a struct |
| An enum | `vm.register!E()`. Members cross as strings |
| One of several types | A `SumType` from `std.sumtype`, which scripts see as a union |
| A type with another representation | `@ScriptCodec!Adapter` |
| A constant | `vm.setGlobal("name", value)`. Containers are copied and frozen |
| A value of any type | A `Value`, declared as `unknown` |
| A signature that D types do not express | `vm.registerFunction(declaration, handler)` |

Declarations, documentation and dispatch come from the same D declaration. Add `@Description` for editors, with as many lines as it needs. For an overloaded free function, mark every intended overload with `@Expose`.

**Classes.** A host-owned object needs an owner: `vm.objectScope().adopt(object)` or `context.objects.adopt(object)`. Closing the owner, or `vm.invalidate(object)`, revokes every wrapper that scripts still hold. A script-owned object lives as long as its wrapper, or as an explicit `vm.lease(object)`. A lone getter and a field marked `@ReadOnly` are read-only. A native object and a Luau closure that retain each other need explicit cleanup.

For an object, a copied value or a shape, `typeof(value)` is the name of its type, and the editor narrows the type with it. `type(value)` is always `"userdata"`. `tostring` and `print` also show that name, until `vm.registerText!Money((money) => money.amount.to!string ~ " coins")` chooses a better text. A text of a class serves its shapes too.

**Records.** A `@ScriptRecord` input requires every field that is not `Nullable` and refuses unknown keys. Nested arrays and maps share the conversion budget. Output tables are frozen, but a buffer or an object inside them is not. Input arrays must be dense. For sparse output, use an array of nullable entries and include its logical size.

```d
@ScriptRecord struct Batch
{
    string unit;
    int[] readings;
}

@Query Batch scale(Batch input)
{
    foreach (ref value; input.readings) value *= 2;
    return input;
}
```

Declarations define each record once, as `export type Batch = {...}`, and signatures use the name. A record can contain itself through an array or a map. `@Description` works on the record and on each field. Two different records with one name are a configuration error, which `@ScriptName` solves.

**Unions.** A `SumType` crosses as a parameter, a result or a field. `typeof(null)` among its types stands for nil. A public text constant of a record is a field with that one value, and tells records apart.

```d
@ScriptRecord struct Hit
{
    enum kind = "hit";
    @Description("Distance from the origin.") double distance;
}

@ScriptRecord struct Miss
{
    enum kind = "miss";
    string reason;
}

@Query SumType!(Hit, Miss) cast_(double angle)
{
    return angle > 0 ? SumType!(Hit, Miss)(Hit(3)) : SumType!(Hit, Miss)(Miss("no target"));
}
```

```lua
local result = cast_(1)
if result.kind == "hit" then
	print(result.distance) -- the editor offers `distance` here and `reason` in the other branch
end
```

A record can be a template. Each instance has a name of its own, made of the template and its arguments: `Page!string` is `Page_string` and `Page!(Item[])` is `Page_Item_list`.

Types that a script could not tell apart do not compile together: two records without such a constant, an enum and a string, or a class and its base. A `Value` is any value instead, and shows as `unknown`.

**Codecs.** `@ScriptCodec!Adapter` on a struct or an enum lets another type cross in its place. `Adapter.Wire` names that type, and `encode` and `decode` convert. The declarations show the wire type. An enum needs a codec to cross as numbers, or if two of its members have one value. Do not register it then.

```d
struct LevelCodec
{
    alias Wire = int;
    static int encode(Level level) { return cast(int) level; }
    static Level decode(int wire) { return wire == 1 ? Level.low : Level.high; }
}

@ScriptCodec!LevelCodec enum Level { low = 1, high = 9 }
```

**Qualifiers.** A value that a script passes is new, so a parameter can be `in`, `const` or `immutable`, also inside an array, and `const(char)[]` receives text. An object of a class or a handle is shared with scripts: a parameter can be `const`, but not `immutable`, and a result can be neither. A type that cannot cross stops the compilation with the function, the parameter and the reason.

**Text.** `string` requires valid UTF-8 in both directions. Use `ByteString` for arbitrary bytes and `Buffer.read` and `Buffer.write` for checked ranges.

**Callbacks.** A D delegate parameter accepts a Luau function for as long as the native call lasts. To keep a function, describe its type and retain it.

```d
auto serve = Declaration.function_("serve", apiType!void,
    Parameter("handler", apiType!(Response delegate(Request))));
vm.registerFunction(serve, (CallContext call) {
    handler = call.argument(0).retain!Function();
});
```

Other handles that a native function receives also expire when it returns, unless it calls `retain()`. The library owns the handles that it writes to reflected fields.

**Manual adapters.** A handler reads arguments with `call.argument(i).read!T()` and answers with `call.append(value)`. The library checks arity, literal string arguments, the capability and the number of results. The handler checks everything else. The context and what it hands out are good for that call only, and refuse any later use.

**Schemas known only at run time.** `vm.refine` narrows the declared types of a registered method, so that the editor knows what a D signature cannot say. Dispatch does not change, and the method still checks what it receives.

```d
vm.refine("Settings", "get", (ref Declaration d) {
    auto volume = d.snapshot();
    volume.parameters[0].type = ApiType.literal("volume");
    volume.type = apiType!double;
    d.overloads = [volume, d.snapshot()];
});
```

**Capabilities.** `@Capability("name")` hides a declaration from every VM whose `VMOptions.capabilities` lacks the name. The list is fixed at creation. Check permissions on individual resources inside the D implementation.

### Shapes

A script-owned class that implements `NominalObject` can carry several script types over one D class. Its `bindingType` names the type of each object, and its `bindingKey` makes two objects of one class the same value for scripts. Register the class, then a shape for each type, parents first. The first shape has the name of the class.

The members of a shape are the `@Expose` methods of host objects. The first parameter is the object that the script uses, after the `Completion` if there is one, and signatures leave it out.

```d
final class LampMembers
{
    @Expose @property double level(Lamp lamp) { return lamp.level; }
    @Expose @property void level(Lamp lamp, double value) { lamp.level = value; }
    @Expose @Description("Changes the level over time.") void fade(Completion!void done, Lamp lamp, double seconds)
    {
        done.start({ animator.fade(lamp, seconds, () { done.succeed(); }); });
    }
}

final class LanternMembers
{
    @Expose @Query double oil(Lamp lantern) { return lantern.oil; }
}

vm.register!Lamp();
vm.registerShape!Lamp("Lamp", "", null, new LampMembers);
vm.registerShape!Lamp("Lantern", "Lamp", null, new LanternMembers);
vm.setGlobal("lantern", new Lamp("Lantern"));
```

```lua
lantern.level = 0.5
lantern:fade(2) -- waits
print(lantern:oil())
```

Names, descriptions, defaults, overloads, `@Query`, `@Capability` and suspension come from D, as in a class. A shape has the members of its bases and cannot replace them. A method refuses an object of another shape, also one that a script saved before.

Use a `ManualBinding` for a member that is known only at run time, such as one that a data file describes. Both kinds fit in one shape. The handler of a method finds the object in argument 0 and the arguments of the script after it. The one that writes a property finds the new value in argument 2.

```d
auto tag = ManualBinding(Declaration.property(field.name, apiType!string),
    (CallContext call) { call.append(tags[call.argument(0).read!Lamp.id]); });
vm.registerShape!Lamp("Torch", "Lamp", [tag], new TorchMembers);
```

With `finish`, `invoke` returns a Luau function that runs as the method and can wait, and `finish` checks what it returned. Such a method, or a function that a property holds, can call itself through `object:method()` about 200 levels deep, as any function that Luau calls from native code. A deeper call fails with an ordinary error.

`registered!T(key)`, `registeredValues!T()` and `registeredCount!T()` find live objects without keeping them alive. To revoke every object of a class, call `vm.invalidate` on each one that `registeredValues` returns.

## Runtime and tasks

A `Runtime` owns its `VM` and advances only inside `step`.

```d
auto runtime = new Runtime;
scope(exit) runtime.close();
runtime.context.start(source, "@project/main.luau");
while (runtime.step(secondsSinceStart, StepBudget(64, 8.msecs)).pending)
    waitForNextTick();
```

Two clocks take part:

- The first argument is a clock of the host that never goes back. `task.wait`, `task.delay` and `signal:wait(timeout)` use it, so a simulation that pauses or jumps takes them along.
- The time limits of external operations use the real clock, because a service does not follow a simulation. So does the budget.

The budget has three parts:

- `resumes` limits how many tasks run. Zero only polls.
- `elapsed` stops new admissions. What did not start stays queued. Operations that wait for a gate follow it too, except that a step always starts one that has its places.
- `perResume` tightens the execution limit of each task in this step.

`elapsed`, `perResume` and `Limits.deadline` count real time, and that includes the time in which the operating system pauses the process. On an overloaded machine a limit of a few milliseconds can end a healthy task. Leave a margin: choose `Limits.deadline` and `perResume` to stop a script that runs away, not to match what a healthy one needs, and divide the work of a frame with `resumes` and `elapsed`, which end no task.

`StepResult` tells what remains, and `budgetExhausted` that a budget left work behind. `runtime.pause(time)` tells how long the host can sleep. It is zero if a step would do something now, `Duration.max` if only `wake` can bring work, and otherwise the time until the first timer or time limit, on whichever clock it runs.

Another thread can answer an operation or cancel a task while the runtime rests. It then calls `RuntimeOptions.wake`, which posts to the event loop of the host and returns. It must not wait for the thread of the runtime, because `close` waits for it. A host without a loop uses a `WakeSignal`:

```d
auto signal = new WakeSignal;
options.wake = &signal.notify;
auto runtime = new Runtime(options);
immutable start = MonoTime.currTime;
double seconds() { return (MonoTime.currTime - start).total!"usecs" / 1e6; }
// ...
while (runtime.step(seconds, StepBudget(64, 8.msecs)).pending)
    signal.wait(runtime.pause(seconds));
```

A simulation has no reason to sleep. It can jump to `StepResult.nextWake`, the time of the next timer on its own clock.

A notification that arrives before `wait` is kept, and several can merge, so check for work after waking. No call of `wake` is running or starts after `runtime.close` returns.

Scripts use `task.spawn`, `task.defer`, `task.delay`, `task.wait`, `task.join`, `task.checkpoint` and `task.cancel`. `Task.cancellation` and `VM.cancellation` can be requested from any thread. Requests take effect in no particular order.

A context starts tasks, and they belong to it. Use `runtime.context` for work that has no context of its own.

| Call | Use it for |
| --- | --- |
| `context.startModule("@project/main", args...)` | A script of the catalog. The module returns a function, which runs with the arguments. The task itself imports the module, so a failure to load it is a failure of the task, and starting it again does not compile it again |
| `context.schedule(fn, args...)` | A function that the host already holds, such as a handler that a script registered |
| `context.start(source, name)` | A source outside the catalog, such as a line of a console. Each call compiles it |

A task that waits gives its turn away. What it waits for decides when the next one comes:

| Wait | The task continues |
| --- | --- |
| A function of the host that answered before it returned, `task.join` or a signal | In the step in which the answer, the end or the event came, after the tasks that are queued already |
| A function of the host that answers later | In the step that finds the answer |
| `task.wait` and `task.delay` | In the first step whose time reaches theirs |
| `task.checkpoint` and `task.defer` | In the next step |

So a script can make many calls whose answers are ready in one step. Each turn counts against `resumes` and `elapsed`, and a script that never stops asking continues in the next step.

A coroutine runs one task after another, so `coroutine.running()` can return the same value in different tasks. Use it to compare coroutines within a task, not as the identity of one. Scripts cannot resume or close the coroutine of a task.

## Ownership

Contexts form a tree under `runtime.context`. Closing one cancels its tasks and retires everything that it and its children own, newest first: tasks, native resources, objects, signals, subscriptions and handles.

```d
auto app = runtime.context.child();
app.own(() { connection.close(); });
app.start(source, "@project/app.luau");
// ...
app.close();
```

- `close` refuses new work at once and releases everything before it returns. Inside a step or a callback, the release waits for the next safe point.
- `own` runs its cleanup exactly once, at an early `handle.close()` or with the owner. A cleanup cannot enter the VM or the scheduler. If it throws, the others still run, and `runtime.cleanupFailures` counts it, also after `close`.
- `task.closeOwnerOnFailure()` retires the context when its entry fails.
- `task.onFinish` accepts one `nothrow` bookkeeping delegate.
- `canSchedule(count, true)` tells whether that many tasks and a context fit now. It reserves nothing.

A task that a script starts belongs to the context of the running task, not to the context whose code created the function.

**The end of a step.** `runtime.onStepEnd((bool drained) => ...)` runs code of the host after the tasks of each step, for work that follows from many of them and is done once. It can call functions of the VM and `context.schedule` tasks, which the rest of the budget still runs in the same step. `drained` tells whether every task that was due ran. Return true if something is left for the next step, and `pause` lets the host go on at once.

**When a script is over.** Three facts are independent, and a host usually wants the second one:

| Fact | Meaning |
| --- | --- |
| `task.status` | The main function returned, failed or was cancelled. Its listeners and timers go on |
| `context.idle` | Nothing of the context can act anymore: no task, listener, signal, resource, object, handle or child |
| `context.closed` | The context ended and released everything |

`context.closeWhenIdle()` turns the second into the third in the next `step` or `collect`, never inside the call, so a short script gives its place back and a script with a listener stays. A context that has not owned anything yet waits for its first work, so close it yourself if its first `start` fails. `context.onClose` accepts one `nothrow` bookkeeping delegate and reports every end, whatever caused it.

**What a script costs.** `context.usage` counts the runs of the tasks of a context and of its descendants, their total time and the longest one. A run lasts until the task waits or ends. The time is real, whatever clock `step` receives, and includes native callbacks. Reading it costs the same for any number of descendants. A context that ended stays readable, and its numbers stay in those of its parent.

**What closing costs.** Closing is not divided over several steps. Its time grows with what the context owns, and for a VM with the size of its heap. So does a full `collect`. Close a large VM outside a frame that has a deadline.

## Modules and projects

A runtime resolves imports in a finite catalog of sources in memory. Add them before the first load with `addModule`, or with `addProject(snapshotProject(directory))`.

| Prefix | Content |
| --- | --- |
| `@project` | Sources of the application |
| `@native` | D modules and objects published with `registerModule` |
| `@std` | Modules of this library: `@std/signal` and `@std/json` |

To use one project in several runtimes, compile it once. Any number of runtimes and threads can share the result. If sources do not compile, one exception lists all of them.

```d
auto project = snapshotProject(directory).compile;
foreach (runtime; runtimes)
    runtime.addProject(project);
```

`registerModule!api("@native/name")` publishes the `@Expose` members of a D module. Functions that need state of the host are methods of an object, and `registerModule` publishes the `@Expose` methods of one or several objects as the functions of one module. Names, descriptions, defaults, overloads and suspension come from D in both cases.

A D module can publish functions, constants, enums, and types marked with `@ScriptClass` or `@ScriptValue`. `@Expose` on anything else is a compile error that names the member and the reason, and a member without `@Expose` stays private to the host. Mark a type where it is declared, not through an alias, and use `@ScriptName` if scripts need another name. D shows an alias with the attributes of its target, which has two consequences:

- `@Expose` on an alias of an unmarked declaration has no effect, and the compiler cannot report it.
- An alias of a marked type is refused, even without `@Expose`. To use such a type under another name inside the module, write `import types : Local = Shared;`.

```d
final class Shop
{
    private int[string] stock;

    @Expose @Query @Description("Counts one product.") int count(string product)
    {
        return stock.get(product, 0);
    }
}
runtime.registerModule("@native/shop", new Shop, new Prices(currency));
```

- A relative path resolves from the module that contains the call. In `package/init.luau`, `./name` is a sibling of the package and `@self/name` a child.
- `addAlias` gives a root a short name. Module and alias names match exactly, and two names that differ only in case are refused.
- A module runs once and must return one value other than nil. Its result, or its failure, is kept. If the importing task runs out of time or is cancelled, the next import starts the module again.
- A module can mark its values with `export` in place of a final `return`: `export const limit = 3`, `export function find() end`. The exports form a read-only table, and only one of the two styles fits in a module. A module that exports nothing but types still returns a value.
- Modules cannot import each other in a cycle. The error names the path of the cycle. The editor alone does not report it.
- Initialization cannot wait or start tasks. Export a function for that work.
- `runtime.importModule!T("@project/settings")` reads the result of a module, under the same rules. It works inside `runtime.readOnly`, where a module that loads for the first time cannot have effects.
- `RuntimeOptions.compile` holds the options that compile entries and imported sources: the largest source and whether to optimize, independently of the build of the application. A `Chunk` that was compiled before keeps its own.
- `snapshotProject` takes every `.luau` file, except those of definitions. It ignores names that start with a dot, such as `.git`, because no module can have them, and refuses links. `ModuleLimits` bounds the number of files and their total size.
- `runtime.restrictModule("@native/shop/host", "@native/shop")` hides a module of the host from everybody but the modules that follow. They import it at their top level, while they load, and a function of theirs that runs later cannot. For any other script the module does not exist: the error is the one of a missing module, and no description or analysis file mentions it. An importer in Luau is part of the workspace for editors, so give editors a text with only its types in its place.
- `resolveModuleHandles` lets an application import by native handle. It runs even for a cached module, so a retired handle grants nothing.

## JSON

`require("@std/json")` returns `decode(text)`, `encode(value)`, `null` and `object(fields)`. A runtime compiles it with the first import.

```lua
local json = require("@std/json")
local order = json.decode('{"id": 7, "note": null, "tags": {}}')
assert(order.note == json.null)
json.encode({ id = order.id, tags = order.tags, items = {} }) -- {"id":7,"tags":{},"items":[]}, in any order
```

- `decode` accepts exactly the texts of RFC 8259, in UTF-8 without a byte order mark and with at most 128 levels. A number beyond the range of a double and half of a surrogate pair are refused. The last of several equal keys counts.
- Null arrives as `json.null`, because nil would remove the field.
- An empty table is a list. `json.object({})` is an empty object, and an object that was read stays one. An empty map that a function of the host returned is an ordinary empty table and becomes `[]`, so write `json.object(map)` where the reader expects an object.
- `encode` refuses what JSON does not express: a number that is not finite, a list with a hole, a table with items and fields, a key that is not a text, a text that is not UTF-8, a function and a table that contains itself.
- Numbers are doubles. A number that `encode` wrote reads back as the same one, but an integer above 2^53 in a text from elsewhere loses precision. Ask the service for such an identity as a text.
- A failure is a `HostError` with the code `json`. One of `decode` names the line.

## Signals

```d
auto scored = context.newSignal!(string, int)();
runtime.vm.setGlobal("scored", scored);
scored.emit("blue", 3);
```

Scripts receive only the observer, with `connect`, `once` and `wait`. Each delivery runs in a task that belongs to the context of its listener, in connection order. An `emit` queues every listener or fails without queuing any. `emitBounded` also limits their number and returns the tasks. A disconnect discards deliveries that have not started.

A signal ends with its context, or earlier with `scored.close()`.

Scripts create their own with `require("@std/signal").new()`. When the garbage collector finds that nothing refers to one or to its event anymore, its listeners end by themselves. Events that were already emitted still arrive. A task that waits on a signal keeps it, so give a doubtful wait a timeout.

The opposite case is a host signal that no script can observe anymore. Call `closeWhenAbandoned` on a new signal, and it closes once nobody holds its observer, a listener or a wait. `onClose` tells when to remove it from a cache. Both kinds of end depend on the collector, so they come later than the last use. `runtime.collect()` settles them at once.

## Work outside the VM

A function whose first parameter is a `Completion` suspends the calling task until a worker answers. This works the same way for global functions, exposed methods, module functions, delegates and manual bindings, and the editor shows an ordinary function that returns the result.

```d
@ScriptRecord struct Page
{
    int status;
    string text;
}

void fetch(Completion!Page done, string address)
{
    Request request;
    done.timeout = 10.seconds;
    done.onCancel((reason) nothrow { request.abort(); });
    done.start({
        request = client.get(address, (status, text) { done.succeed(Page(status, text)); });
    }, service);
}
runtime.vm.registerFunction!fetch();
```

The result can be any type that scripts receive, as long as no thread can change it afterwards: scalars, strings, records and immutable containers. `Completion!void` only ends the wait, and `Completion!(Returns!(A, B))` returns two values.

**Who owns what.** The binding runs on the thread of the runtime.

1. Before `start` nothing exists outside. The binding can check its arguments, throw, or answer at once with `succeed` or `fail`.
2. `start` runs the work, now or when a place is free. The work launches the worker as its last action, because an exception from it means that nothing is running.
3. From then on the host owes exactly one answer, from any thread that Druntime knows. That also holds if the binding throws after `start`, and if the operation was cancelled.

A binding that returns without an answer or a `start` fails at once, instead of leaving its script waiting forever.

A host that starts threads keeps them and waits for each one with `join` before the process ends. A few threads that live long and take work from a queue serve better than one for each operation.

**When nobody waits anymore.** `cancelled` tells the worker why: the task ended, the time ran out or the runtime closed. `onCancel` tells the thread of the runtime, so the host can stop its own I/O. The operation keeps its places until the worker answers, because the worker is still busy. Such an answer returns false and reaches nobody.

**Time.** A script waits for `RuntimeOptions.operationTimeout`, 30 seconds unless the host chooses another value, or for the `done.timeout` of its binding. An expired queued operation never launches its worker. Both time limits count real time from the call, including the time in a queue, and accept at most `int.max` milliseconds. `Duration.max` means no limit. Use it for an operation that waits for a person, such as a dialog.

A cancelled or expired operation may still have taken effect. A script that repeats a purchase after a timeout can buy twice, so give an operation that changes something an identity that the service recognizes.

**Limits.** `RuntimeOptions.maxPending` bounds all operations of a runtime. A `Gate` bounds the ones that share it, and the host decides what it stands for:

```d
auto service = new Gate(16, 32); // 16 at once, and 32 more wait in order
auto user = new Gate(2, 4);
// ...
if (!done.start(work, user, service))
    done.fail("Try again later", "busy");
```

An operation takes a place in every gate at the same moment or waits for all of them. While it waits, it keeps a claim on each, so a later operation cannot starve it. `start` returns false when a queue is full, and a binding that ignores this fails with the code `limit`.

A script in a coroutine of its own, inside a library callback such as the one of `table.sort`, or outside a task cannot wait. The call then fails before the binding runs.

## Errors that scripts can tell apart

An error of the host has the type `HostError`, with a `message` and a `code`:

```lua
local ok, page = pcall(fetch, address)
if not ok and typeof(page) == "HostError" and page.code == "timeout" then
	retryLater()
end
```

The code is the text that the host chose in `done.fail(message, code)` or `new LuauException(kind, message, code)`, and otherwise the name of the `Failure`, such as `argument`, `limit`, `timeout` or `nativeFailure`. A signal that closed has the code `closed`. The host reads the same text in `Diagnostic.code`.

A refused argument has the code `argument`. The message names it, the part that does not fit and what would, as in `Argument order, field items, item 2: expected number` or `Argument h: expected Hit | Miss`. A delegate has no names for its parameters, so the message counts them.

An exception of the application says nothing to a script unless the host converts it. Each library registers the classes that it throws, before the first load:

```d
runtime.vm.registerException((ShopError failure) =>
    new LuauException(Failure.argument, failure.msg, "shop"));
```

The closest registered class of an exception decides, and each class has one converter. If it returns null or throws, the script reads the generic message and `nativeErrorSink` receives the original. A converter cannot use the VM.

## Decisions without side effects

`runtime.decide(fn, args...)` asks a script for a boolean and refuses every effect meanwhile. Native operations count as effects unless they are marked with `@Query`, `Declaration.query` or the query argument of `bind` and `registerFunction`. A refused effect rejects the decision even if the script catches the error. `runtime.readOnly` guards native calls of the host in the same way. Neither lets the host start a task or call `runtime.step`. State inside Luau can still change.

## Limits, output and failures

`VMOptions.limits`, `RuntimeOptions` and `RuntimeOptions.modules` hold every ceiling, and `stats` the current use. [Security](security.md) tells how strict each one is.

- `Limits.vmBytes` is what a VM may use, garbage included. The collector works harder as the room shrinks, so a script whose live data comes close to the limit gets slower before it fails. Leave some room.
- `vm.reserveNative(bytes)` counts memory of the host against `Limits.nativeBytes`.
- `print` shows texts, numbers, vectors and the message of a `HostError`, `null` for `json.null`, and what `registerText` chose for everything else, or its type. It runs no code of the script, such as `__tostring`.
- Printed output never fails a script. The excess is discarded and counted in `VMStats.logDropped`.
- A failure arrives as `LuauException` with a bounded `Diagnostic`: kind, message, source, line and trace. The source and the line are those of the innermost script, and the trace leaves out the Luau libraries of the runtime. `RuntimeOptions.errorSink` receives the failure of each task once, and `Task.diagnostic` keeps it.
- `context.report(LuauException.at("@project/shop.luau", 12, Failure.argument, message))` hands a failure that the host found to the same sink, with the line that the host chooses. It suits a mistake that shows long after the script made it.
- A name that does not exist brings the closest one along: `Lamp has no member levle. Did you mean level?` `closestName` finds it for messages of the host.
- An exception of the host reaches scripts as a generic message, because its text can contain paths or credentials. `VMOptions.nativeErrorSink` receives the original, unless `VM.registerException` turned it into an error for the script.
- An `Error` of a host function, such as a failed `assert` or an index out of range, writes itself to stderr with its file, line and trace, and ends the process. For what a script can cause, use `enforce` or throw an `Exception`. A build without checks, such as one with `releaseMode`, does not detect an invalid index outside `@safe` code.
- Heap counters report requested bytes. Resident memory is lower while pages of the heap stay untouched, and the C library can keep freed memory for later use. Measure the process to plan its size.

## Rate limiting

`meykolau.limits` depends on nothing else. An application can use only `meykolau:limits`.

```d
import core.time : MonoTime, seconds;
import meykolau.limits;

immutable rate = Rate(20, 1.seconds, 5); // 20 per second, up to 5 at once
Meter requests;
auto admission = requests.take(rate, MonoTime.currTime);
if (!admission)
    scheduleRetry(admission.retryAfter);
```

A `Rate` is a policy that many subjects share. A `Meter` is the 16-byte balance of one subject. The arithmetic is exact, so the admitted total never exceeds the burst plus the rate. A refusal charges nothing and tells when the same request fits. `Duration.max` marks one that never will.

- An impossible policy, such as a negative period, fails in the constructor.
- `meter.change(from, to, now)` moves a subject to another policy and keeps what it has spent. A new meter would hand out a full burst.
- A meter for which `idle(rate, now)` holds equals a new one, so a table of subjects can drop it.
- `takeAll` charges several meters or none of them, such as the one of a user and the one of a service. A refusal by one spends nothing of the others. Name each meter once, because a request that repeats one is always refused.
- For a limit for each user, keep a `Meter[string]` and drop the idle entries from time to time.
- The caller synchronizes a meter that several threads use.

## Editors and the command line

`vm.api` describes what scripts find, as `definitions` for the analyzer, `json`, `markdown` and a `moduleStub` for each native module. Declarations carry the descriptions of types and members as `---` comments. `editorDocumentation` holds those of globals, which luau-lsp reads only from JSON. `runtime.analysisFiles()` produces a workspace for luau-lsp with the same modules and aliases. It contains the source of the whole catalog, so build a separate `Runtime` with only the authorized modules for an external creator. Pass the same identity to `analysisFiles` and `editorDocumentation` if it is not `@host`.

```sh
meykolau run entry.luau --root DIRECTORY    # run a script
meykolau test --root DIRECTORY              # run every test_*.luau in a runtime of its own
meykolau check entry.luau --root DIRECTORY  # analyze it with LUAU_LSP, or luau-lsp on PATH
meykolau dump-api --format json
```

`run` ends when no task is left, or when no timer is left to wake the others. The run as a whole has no time limit, and each execution of a script keeps its own.

`test` compiles the whole project first and reports every error together. Each test runs on a simulated clock that jumps to the next timer, so `task.wait(3600)` takes no time. A test fails if an error reaches the runtime, if it waits for something that nothing can cause, or if it runs longer than `--limit SECONDS` of real time, 30 by default. The others run in every case.

`verify` leaves the program in `cli/meykolau`.
