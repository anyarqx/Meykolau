# Meykolau

Embed Luau in D applications. Use a VM for synchronous calls or a Runtime for managed tasks, modules, signals and external completions.

## Build and run

An application needs LDC, DUB, Python 3.12+, CMake, Ninja and a C++ compiler. On Windows use an x64 MSVC developer shell. Prepare the native archives in the **same package directory** that DUB will link. For a DUB registry dependency use `dub fetch meykolau@VERSION`, then `dub list` to locate that version. In its directory run

```sh
python3 tools/dev.py native
```

This downloads and verifies pinned Luau if missing. It uses the system C++ toolchain and installs no D compiler or language server. Add `dependency "meykolau" version="VERSION"` to the application's `dub.sdl`, replacing VERSION with the selected release. For development from source use `dependency "meykolau" path="../Meykolau"` instead. Run `dub run --compiler=ldc2` from the application. DUB builds the static D library and supplies its native link inputs. Rerun `native` after changing the bridge or Luau. Both D profiles use the same optimized native archives. DUB tracks the archives and embedded scripts.

```d
import meykolau;

int increment(int value) { return value + 1; }

void main()
{
    auto vm = new VM;
    scope(exit) vm.close();
    vm.registerFunction!increment("increment");
    auto answer = vm.execute!int("return increment(41)", "demo.luau");
    assert(answer == 42);
}
```

### Developing the library

`python3 tools/dev.py bootstrap` installs the verified LDC, DUB and Luau LSP releases under `build/tools` for development and analyzer checks. Windows bootstrap also needs 7-Zip. Run `python3 tools/dev.py verify` for both profiles and editor tests, `bench` for current workloads and `sanitize` on Linux with Clang for the C++ boundary. Set `LUAU_LSP` or put luau-lsp on PATH for CLI analysis.

## Ownership and scheduling

A VM belongs to its creating OS thread. Close it explicitly. Registration takes place before the first public load. Each load creates a distinct environment over the shared readonly base. Use `compile` to share compiler output, `VM.load` to obtain a retained function and `Function.call` to invoke it synchronously.

Reference assignment aliases a retention. Release invalidates the aliases. Use `retain()` for a separately owned handle. Typed callback reference arguments expire on return. Host-owned native objects require explicit invalidation. Script-owned wrapper collection enqueues native release work. The owner drains it at VM checks. An explicit `ObjectLease` can extend the native lifetime. Native objects and Luau closures that retain each other need explicit owner cleanup.

A fresh callback result can transfer its retention in one expression.

```d
vm.registerDelegate("allocateBytes",(uint n) => transfer(vm.newBuffer(n)));
```

An ordinary result borrows the host's retention. `transfer` applies to the whole returned value, including nullable handles, arrays, map values, dynamic values and multiple returns. An adapter can use `call.append(transfer(value))`. For mixed ownership, make an independent `retain()` of the borrowed leaf before building a transferred composite. All aliases of each transferred retention expire after publication or a failed publication. Scope-owned and foreign handles cause rejection and stay with their owner. While constructing several fresh values, the host owns each until it hands the complete result to the boundary. A manual declaration supplies the precise shape of an arbitrary table or function. Codec wire types support copied scalars, text, bytes, vectors, enums, nullable values and containers of copied values.

A Runtime owns its VM. Start entry scripts with `start` and call `step(monotonicSeconds, resumeBudget)` from the owner thread. Workers complete a typed sink with an owned scalar or immutable text payload. A late completion after cancellation or close returns false. Use `step(simulationTime, StepBudget(64, 8.msecs))` to combine a resume count with elapsed time from the monotonic clock. The count-only overload allows one second per step. A zero count polls outstanding work. A positive duration up to `int.max.msecs` is required. The elapsed budget stops new admissions. An admitted driver has its own VM execution limit and fails once if it exceeds it. Unstarted work stays queued. Check `budgetExhausted`, `pendingExternal` and `nextWake` to drive the next tick. Cleanup, compilation, GC, OS scheduling and native calls can overrun the soft elapsed limit. A blocking native function runs until it returns. Source compilation also runs outside the VM allocator and interrupt budget. Use a separately supervised process for hostile workloads.

The [embedding](examples/embedding/source/app.d), [binary](examples/binary/source/app.d) and [automation](examples/automation/source/app.d) consumers exercise the production package. Use the embedding program's `definitions`, `json` or `markdown` argument to inspect its registered API.

## Binding a native API

Annotate a class with `@ScriptClass(Ownership.hostOwned)` or `@ScriptClass(Ownership.scriptOwned)`. Put `@Expose` on each public field, method or property accessor that belongs in the script API. A lone getter and a field marked `@ReadOnly` are readonly. Register the type with `vm.register!T()`. Publish a constructor or static method namespace with `vm.exportType!T("Name")`. Construction requires an explicit `@Constructor`. Use `@ScriptValue` for immutable scalar-storage values and `@ScriptCodec!Adapter` for a type with an explicit wire representation.

`vm.objectScope().adopt(object)` establishes a host owner for objects created by native factories. Keep that scope and close it when the owner's resources expire. A script-owned value survives while its wrapper or a host lease is live. A buffer or thread handle received as a typed callback argument or property setter argument expires on return. Call `retain()` to keep an independent handle. The library owns the handles it writes to reflected fields and releases them on replacement or invalidation. Transfers of strings validate UTF-8. Use `ByteString` for arbitrary bytes and `Buffer.read/write` for checked range copies. By-copy array/map conversion checks shape, depth, keys and aggregate size.

Use `@ScriptRecord` on a plain D struct for a closed by-copy table. The public fields supply the declaration and runtime conversion together. Inputs require all non-nullable fields and reject unknown keys. Nested arrays and maps share the conversion budget. Output tables and their copied child tables are frozen. For sparse **output**, use an array of nullable entries and include a logical size. Input arrays must be dense. A frozen table does not freeze a referenced buffer or revoke an object's methods. Reference leaves follow ordinary borrow and transfer rules.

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

`runtime.decide(fn, args)` checks a synchronous boolean predicate. Native operations default to denied in a decision. Opt in a reviewed getter or function with `@Query`, a manual binding with `Declaration.query`, or a delegate with the query flag on `bind` or `registerDelegate`. Field reads are allowed. Writes, scheduling, cold imports and unclassified calls reject the decision even if Luau catches the error. `runtime.readOnly` also guards native effects during host-directed module initialization. The host must enforce resource rights independently. Luau-local state may still change.

Registering a standalone function opts it in. For an overloaded free-function name, mark every intended sibling with `@Expose`. The same filtered declarations drive documentation and dispatch. Each nominal script type name identifies one D type per registry. A consumer can map its own qualified identifiers onto those public names. Manual adapters get callback-scoped handles from `argument(i).read!T()` and independent retentions from `retain!T()`. The library checks arity, singleton string arguments, capability and result count. The handler owns remaining refinements, return type and resource authorization.

A VM's capability list is fixed at creation. Use `@Capability("name")` on a declaration and check resource-specific policy inside the D implementation. A manual adapter receives a `CallContext`. Its structured `Declaration` supplies the same parameter, return and capability metadata used by automatic bindings. A standalone `ApiRegistry` can produce definitions, JSON, Markdown and editor documentation without running script code. See the manual literal-name factory in the [embedding consumer](examples/embedding/source/app.d).

## Running a project

After `verify`, run the CLI from the repository root. On Windows use the corresponding `.exe`.

```sh
cli/meykolau run entry.luau --root tests/project
cli/meykolau test --root tests/project
cli/meykolau check test_task.luau --root tests/project
cli/meykolau dump-api --format json
examples/embedding/embedding
examples/binary/binary
examples/automation/automation
```

Each runtime snapshots a finite module catalog before its first public load. Relative imports resolve from the requiring chunk's logical source ID. Hosts can use `moduleRequest(sourceId)` to obtain the absolute require spelling for a canonical source, including a nested `init.luau`. Native modules live under `@native`, embedded modules under `@std`, and project code under `@project`. Module success and failure are cached for the lifetime of one runtime. Module initialization is synchronous. Put work that spawns or waits in an exported start function. `Runtime.analysisFiles()` produces an isolated tooling tree with the same aliases and native exports. The full projection contains the catalog owner's source. Construct a separate Runtime with only authorized modules and capabilities for a creator. A registered native interface projects its stub and public definitions. Keep privileged projections private. In `package/init.luau`, `./name` selects an outer sibling and `@self/name` selects a child. For a plain file module use a relative or configured alias. The catalog checks module and configured alias spellings exactly. The reserved `@self` keyword accepts case variants following upstream Require. It rejects reserved aliases and case collisions without regard to case. A filesystem-backed editor may accept case variants on a case-insensitive host or traverse a parent directory. Use the catalog to validate imports and give untrusted tooling an isolated workspace containing only authorized data. `RuntimeOptions.releaseCompileProfile` selects compiler optimization for entries and imported source independently of the D build. Open `build/analysis` in the editor after `verify` to inspect the automation project.

A child context owns its tasks and subscriptions. Use `runtime.newSignal!int(context)` when a host producer should end with its owner. A producer created without an explicit context belongs to the runtime root and can close independently. A host can leave a nullable Signal field empty until its first observer asks for it. Keep the producer private and expose only `observer()` or a reflected signal. Disconnecting or closing releases pending listener admissions. A D disconnect or producer close requested inside script execution takes effect at the next scheduler safe point. Already-started listeners follow their task context. `context.requestClose()` requests idempotent cleanup at an idle scheduler boundary from within a callback. Listener invocations start in connection order. Separate trust domains use independent VMs. Native async operations accept a `Completion!T` as their first argument. A worker can publish exactly once. Its input and result must be independently owned. The owner thread delivers the result during `step`. Cancellation discards delivery. Host code remains responsible for stopping external I/O and disposing its resources.

Configure resource ceilings through `VMOptions.limits`, `RuntimeOptions` and `RuntimeOptions.modules`. VM heap statistics count requested bytes. `growthAttempts` counts allocator growth requests including refusals. `references`, `objects` and `callbacks` are live logical counts. The last counts published closure records. Overload candidates also contribute to native body bytes. The separate native budget charges bound object and callback bodies. Attribute external allocations with `reserveNative(bytes)` and release the reservation on the owner thread. Use the host's memory measurements for GC heap capacity, process RSS and native allocations outside the binding. A `LuauException` carries a bounded diagnostic across the VM boundary. The task error sink receives unobserved task errors once. See the [native audit](docs/boundary.md) for failure and teardown behavior.

### Keyed nominal representations and scoped scheduling

A registered script-owned D class may implement `NominalObject` with its owning VM, a stable key and a registered logical type name. In configuration, register the native representation, then `registerShape!T` in parent-first order. Shapes add typed property or method adapters to ordinary userdata. Use `registered!T(key)` to reuse a live registration and `registeredCount!T` for diagnostics. The VM retires the key with the wrapper registration. A domain owner validates the key's lifetime and revokes a destroyed resource with `invalidate`. The descriptor is shared across instances. `registerNamespace` and the manual `Runtime.registerModule` overload take the same declaration/adapter pairs. A manual handler owns structural validation and any resource-level permission checks.

`runtime.schedule(ctx, functionHandle, args...)` queues an existing function under a live Context. Its managed children and subscriptions inherit that owner. Call `task.closeOwnerOnFailure()` when failure of the entry should retire its whole attachment. `ctx.retire()` revokes new admissions synchronously and disposes at the nearest safe point. Module initialization cannot admit subscriptions.

Use `ctx.objects.adopt(instance)` for revocable host objects and `ctx.references` for retained VM values. Register native cleanup with `auto handle = ctx.own(&dispose)` or `runtime.executingTask.own(&dispose)`. Call `handle.close()` to release early. Disposal is synchronous and exactly once on the owner thread. Keep it bounded and avoid VM entry or scheduling. Exceptions count towards `runtime.cleanupFailures` and other resources still retire. Fatal runtime errors remain fatal. A task accepts one `onFinish` bookkeeping delegate, which must be nothrow and obeys the same reentry restriction. `canSchedule(count, true)` checks immediate capacity for a fresh context and tasks. It makes no reservation.

Use `runtime.resolveModuleHandles` during configuration for applications with native module handles. Validate the borrowed userdata and return the selected absolute catalog request. Resolution runs even for cached exports. The analyzer resolves literal paths. For dynamic references annotate a local alias of `require` with the handle input and an unknown return type.

`signal.emitBounded(limit, args)` admits at most that many new listeners as one batch. The returned tasks run under their subscriber contexts. A host can use their terminal callbacks for in-flight accounting. Existing waiters keep their own task slots.

For a sleeping owner, give `RuntimeOptions.wake` a `new WakeSignal`. After stepping, drain `hasImmediateWork` and wait only up to the next timer or host deadline with `wake.wait(timeout)`. The event retains a notification until consumed by its single waiter. A worker can complete or request cancellation before the wait, and several notifications can coalesce. Recheck work after waking. Use a positive resume budget for delivery. Worker threads touching D references must be registered with Druntime. See [automation](examples/automation/source/app.d).

Pass the same projection identity to `analysisFiles` and `editorDocumentation` when overriding the default `@host`.

See [LICENSE](LICENSE)
