# Guide

- [VM and values](#vm-and-values)
- [Bind D to Luau](#bind-d-to-luau)
- [Runtime and tasks](#runtime-and-tasks)
- [Ownership](#ownership)
- [Modules and projects](#modules-and-projects)
- [Signals](#signals)
- [Work outside the VM](#work-outside-the-vm)
- [Decisions without side effects](#decisions-without-side-effects)
- [Limits, output and failures](#limits-output-and-failures)
- [Rate limiting](#rate-limiting)
- [Editors and the command line](#editors-and-the-command-line)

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

`vm.execute!T(source, name)` compiles, loads and calls once. Each load has its own globals over the shared read-only base.

`Table`, `Function`, `Buffer`, `Thread` and `OpaqueUserdata` are handles. Copies of a handle share one retention, so `release` expires all of them. Use `retain()` for an independent one, `vm.referenceScope()` to release several together, and `Value` for a value of any type.

A host function that returns a fresh handle gives it away with `transfer`.

```d
vm.registerDelegate("allocateBytes", (uint n) => transfer(vm.newBuffer(n)));
```

Without it the host keeps the retention that it returned. `transfer` applies to the whole result, including nullable handles, arrays, maps, dynamic values and multiple returns, and expires every alias. For mixed ownership, `retain()` the borrowed part first. A handle that belongs to a scope or to another VM is refused and stays with its owner.

## Bind D to Luau

| Goal | Use |
| --- | --- |
| A function | `vm.registerFunction!name()`. Its global has the name of the declaration, or the one in `@ScriptName`, or the argument |
| A closure | `vm.registerDelegate("name", dg)` |
| A class | `@ScriptClass(...)` on the type, `@Expose` on each member, `vm.register!T()` |
| Constructors and static functions | `@Constructor` and `vm.exportType!T()` |
| An immutable value | `@ScriptValue` on a struct of plain scalars, and `vm.registerOperator` for its operators |
| A table copied by value | `@ScriptRecord` on a struct |
| An enum | `vm.register!E()`. Members cross as strings |
| A type with another representation | `@ScriptCodec!Adapter` |
| A constant | `vm.setGlobal("name", value)`. Containers are copied and frozen |
| A signature that D types do not express | `vm.registerManual(declaration, handler)` |

Declarations, documentation and dispatch come from the same D declaration. Add `@Description` for editors. For an overloaded free function, mark every intended overload with `@Expose`.

**Classes.** A host-owned object needs an owner: `vm.objectScope().adopt(object)` or `context.objects.adopt(object)`. Closing the owner, or `vm.invalidate(object)`, revokes every wrapper that scripts still hold. A script-owned object lives as long as its wrapper, or as an explicit `vm.lease(object)`. A lone getter and a field marked `@ReadOnly` are read-only. A native object and a Luau closure that retain each other need explicit cleanup.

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

**Text.** `string` requires valid UTF-8 in both directions. Use `ByteString` for arbitrary bytes and `Buffer.read` and `Buffer.write` for checked ranges.

**Callbacks.** A D delegate parameter accepts a Luau function for as long as the native call lasts. To keep a function, describe its type and retain it.

```d
Declaration serve;
serve.name = "serve";
serve.kind = MemberKind.function_;
serve.parameters = [Parameter("handler", apiType!(Response delegate(Request)))];
vm.registerManual(serve, (CallContext call) {
    handler = call.argument(0).retain!Function();
});
```

Other handles that a native function receives also expire when it returns, unless it calls `retain()`. The library owns the handles that it writes to reflected fields.

**Manual adapters.** A handler reads arguments with `call.argument(i).read!T()` and answers with `call.append(value)`. The library checks arity, literal string arguments, the capability and the number of results. The handler checks everything else.

**Capabilities.** `@Capability("name")` hides a declaration from every VM whose `VMOptions.capabilities` lacks the name. The list is fixed at creation. Check permissions on individual resources inside the D implementation.

**Logical subtypes.** A script-owned class that implements `NominalObject` can carry several script types over one D representation. Register the representation, then `registerShape!T` for each type, parents first. `registered!T(key)`, `registeredValues!T()` and `registeredCount!T()` find live objects without keeping them alive.

## Runtime and tasks

A `Runtime` owns its `VM` and advances only inside `step`.

```d
auto runtime = new Runtime;
scope(exit) runtime.close();
runtime.start(source, "@project/main.luau");
while (runtime.step(secondsSinceStart, StepBudget(64, 8.msecs)).pending)
    waitForNextTick();
```

The first argument is a clock of the host that never goes back. Timers and `task.wait` use it. The budget uses the real clock:

- `resumes` limits how many tasks run. Zero only polls.
- `elapsed` stops new admissions. What did not start stays queued.
- `perResume` tightens the execution limit of each task in this step.

`StepResult` tells what remains. Step again soon while `budgetExhausted` holds, and otherwise no later than `nextWake`.

To sleep between steps, give `RuntimeOptions.wake` a `WakeSignal`, drain `hasImmediateWork`, then call `wake.wait(timeout)`. A notification that arrives earlier is kept, and several can merge, so check for work after waking.

Scripts use `task.spawn`, `task.defer`, `task.delay`, `task.wait`, `task.join`, `task.checkpoint` and `task.cancel`. The host uses `runtime.start` for a source and `runtime.schedule(context, fn, args...)` for a function. `Task.cancellation` and `VM.cancellation` can be requested from any thread. Requests take effect in no particular order.

## Ownership

Contexts form a tree under `runtime.context`. Closing one cancels its tasks and retires everything that it and its children own, newest first: tasks, native resources, objects, signals, subscriptions and handles.

```d
auto app = runtime.context.child();
app.own(() { connection.close(); });
runtime.start(source, "@project/app.luau", app);
// ...
app.close();
```

- `close` refuses new work at once and releases everything before it returns. Inside a step or a callback, the release waits for the next safe point.
- `own` runs its cleanup exactly once, at an early `handle.close()` or with the owner. A cleanup cannot enter the VM or the scheduler. If it throws, the others still run, and `cleanupFailures` counts it.
- `task.closeOwnerOnFailure()` retires the context when its entry fails.
- `task.onFinish` accepts one `nothrow` bookkeeping delegate.
- `canSchedule(count, true)` tells whether that many tasks and a context fit now. It reserves nothing.

A task that a script starts belongs to the context of the running task, not to the context whose code created the function.

## Modules and projects

A runtime resolves imports in a finite catalog of sources in memory. Add them before the first load with `addModule`, or with `addProject(snapshotProject(directory))`.

| Prefix | Content |
| --- | --- |
| `@project` | Sources of the application |
| `@native` | D modules published with `registerModule` |
| `@std` | Modules of this library, such as `@std/signal` |

- A relative path resolves from the module that contains the call. In `package/init.luau`, `./name` is a sibling of the package and `@self/name` a child.
- `addAlias` gives a root a short name. Module and alias names match exactly, and two names that differ only in case are refused.
- A module runs once and must return one value other than nil. Its result, or its failure, is kept. If the importing task runs out of time or is cancelled, the next import starts the module again.
- Initialization cannot wait or start tasks. Export a function for that work.
- `RuntimeOptions.releaseCompileProfile` optimizes entries and imported sources, independently of the build of the application.
- `resolveModuleHandles` lets an application import by native handle. It runs even for a cached module, so a retired handle grants nothing.

## Signals

```d
auto scored = runtime.newSignal!(string, int)(context);
runtime.vm.setGlobal("scored", scored);
scored.emit("blue", 3);
```

Scripts receive only the observer, with `connect`, `once` and `wait`. Each delivery runs in a task that belongs to the context of its listener, in connection order. An `emit` queues every listener or fails without queuing any. `emitBounded` also limits their number and returns the tasks. A disconnect discards deliveries that have not started.

A signal ends with its context. Scripts create their own with `require("@std/signal").new()`. With a collectible observer, `abandoned` reports when no script can listen anymore.

## Work outside the VM

A function whose first parameter is a `Completion` suspends the calling task until a worker answers.

```d
void readSensor(Completion!int result, int channel)
{
    pool.submit({ result.succeed(device.read(channel)); });
}
runtime.registerAsync!readSensor();
```

The worker answers once, with `succeed` or `fail`, from any thread that Druntime knows. The payload is a scalar or an immutable string. A result that nobody waits for anymore is refused, and `cancelled` tells the worker early. The host remains responsible for stopping its own I/O.

## Decisions without side effects

`runtime.decide(fn, args...)` asks a script for a boolean and refuses every effect meanwhile. Native operations count as effects unless they are marked with `@Query`, `Declaration.query` or the query argument of `bind` and `registerDelegate`. A refused effect rejects the decision even if the script catches the error. `runtime.readOnly` guards native calls of the host in the same way. State inside Luau can still change.

## Limits, output and failures

`VMOptions.limits`, `RuntimeOptions` and `RuntimeOptions.modules` hold every ceiling, and `stats` the current use. [Security](security.md) tells how strict each one is.

- `vm.reserveNative(bytes)` counts memory of the host against `Limits.nativeBytes`.
- Printed output never fails a script. The excess is discarded and counted in `VMStats.logDropped`.
- A failure arrives as `LuauException` with a bounded `Diagnostic`: kind, message, source, line and trace. `RuntimeOptions.errorSink` receives the failure of each task once, and `Task.diagnostic` keeps it.
- An exception of the host reaches scripts as a generic message, because its text can contain paths or credentials. `VMOptions.nativeErrorSink` receives the original.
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
- The caller synchronizes a meter that several threads use.

## Editors and the command line

`vm.definitions`, `dumpApi`, `reference` and `editorDocumentation` describe the registered API. `runtime.analysisFiles()` produces a workspace for luau-lsp with the same modules and aliases. It contains the source of the whole catalog, so build a separate `Runtime` with only the authorized modules for an external creator. An `ApiRegistry` produces the same documents without a VM. Pass the same identity to `analysisFiles` and `editorDocumentation` if it is not `@host`.

```sh
meykolau run entry.luau --root DIRECTORY    # run a script
meykolau test --root DIRECTORY              # run every test_*.luau in a runtime of its own
meykolau check entry.luau --root DIRECTORY  # analyze it with LUAU_LSP, or luau-lsp on PATH
meykolau dump-api --format json
```

`verify` leaves the program in `cli/meykolau`.
