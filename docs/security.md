# Security

What a script can and cannot do, and what remains for the host.

- [Layers](#layers)
- [Trust domains](#trust-domains)
- [How strict each limit is](#how-strict-each-limit-is)
- [Time and compilation](#time-and-compilation)
- [Data from scripts](#data-from-scripts)
- [Host functions and operations](#host-functions-and-operations)
- [Memory](#memory)

## Layers

A script runs inside three layers. Each one gives different guarantees.

| Layer | Guarantees | Does not guarantee |
| --- | --- | --- |
| Luau | No source text causes memory errors, in the compiler or in the VM | Termination, or a bound on time and memory |
| Meykolau | A deadline and a memory ceiling for each VM, no access that the host did not grant, revocation, bounded conversions | Protection from a defect in Luau, or from the functions that the host exposes |
| Host process | Isolation from other processes and from the machine | |

Upstream states its part in [SECURITY.md](https://github.com/luau-lang/luau/blob/658989e5a686c2983fc47bbf28c20a4733aef232/SECURITY.md). Run code of hostile authors in a separate process with limits of the operating system. The ceilings below keep an honest application responsive and stop an accidental or a clumsy abuse. They are no substitute for that process.

## Trust domains

**A VM is a trust domain.** Two VMs share no Luau value. A handle of one is refused by the other. The hash of a printed address uses a random key for each VM.

**A context is not.** It owns lifetimes. All contexts of one VM share its globals, its modules and every object that one script hands to another. A function acts for the task that calls it, whatever context created it. Give each customer a VM.

**Authority is what a script can reach.** It starts with the globals, the native modules and the arguments that the host passes. A capability that the VM lacks removes the declaration, so no reference to it exists. Closing an owner, or `VM.invalidate`, revokes an object for everyone who holds it.

**Standard library.** Scripts get `math`, `table`, `string`, `utf8`, `bit32`, `vector`, `buffer` and `coroutine`, all read-only, and most of the base library. These are missing: `getfenv`, `setfenv`, `newproxy`, `gcinfo`, `collectgarbage`, `loadstring`, `debug`, `os`, `coroutine.finally`, `table.foreach` and `table.foreachi`.

**Bytecode.** The VM loads only what `compile` produced in the same process. There is no way to load bytecode from elsewhere, because Luau does not validate it.

**Messages.** Scripts never see a path of the host or an address, and the text of a host exception only if a converter of `VM.registerException` chose it for them.

## How strict each limit is

| Limit | Kind | Detail |
| --- | --- | --- |
| Heap, `Limits.vmBytes` | Strict | An allocation above it fails inside the script. Only the end of a task can pass it, by the few pages that hold a small stack |
| Counts and sizes in `Limits`, `RuntimeOptions` and `ModuleLimits` | Strict | Checked before the work |
| Deadline of a call, `Limits.deadline` and `StepBudget.perResume` | Cooperative | See [Time and compilation](#time-and-compilation) |
| Time of a conversion | Cooperative | At most the execution limit again, counted from its first few hundred entries |
| `StepBudget.elapsed` | Approximate | Stops admissions. The task that runs, native callbacks and cleanup finish |
| Compilation | Size only | See [Time and compilation](#time-and-compilation) |
| Rates in `meykolau.limits` | Exact | On the clock that the caller passes |

## Time and compilation

**Deadline.** Luau checks it at calls, at loops and inside pattern matching. Upstream warns that [one long library call](https://luau.org/sandbox/) escapes that check, and a few lines of script are enough to do it for minutes. Meykolau therefore also checks it whenever the heap grows, while a chunk loads, and inside `string.find`, `string.split` and `table.sort`. Library calls that remain do work in proportion to the heap, so a smaller heap also means a more precise deadline. The time ends the outermost call even if the script catches the error. A native callback runs to its end. Bound its work, or answer through a `Completion`.

**Real time.** `Limits.deadline`, `StepBudget.perResume` and `StepBudget.elapsed` use the real clock. The time in which the operating system pauses the process counts too, so on an overloaded machine a limit of a few milliseconds can end a healthy task. `elapsed` only postpones tasks. Leave a margin in the other two.

**Compilation.** Time and memory grow in proportion to the source and use the memory of the process, outside every VM. Nothing interrupts it. `CompileOptions.maxSourceBytes` bounds each source, and `RuntimeOptions.compile` sets it for the entries and the modules of a runtime. `compile` needs no VM, so a worker thread or a separate process can run it.

## Data from scripts

**Stack.** A thread that compiles or runs scripts needs a stack of at least 2 MB. A deeply nested script can use about 1 MB, and an overflow of the stack ends the process. The threads of a program that DUB links have 8 MB by default, also on Windows. A host that links another way, uses a `Fiber` or gives a thread a size of its own has to provide the 2 MB. Without DUB, the main thread of a Windows program usually has 1 MB.

**JSON.** `@std/json` is ordinary Luau inside the VM. The heap limit, the deadline and a depth of 128 levels bound what a hostile text can do, and a defect in it stays inside the sandbox.

**Colliding keys.** Scripts can construct texts and numbers that collide in the hash tables of Luau and of D. Both only cost time, and the deadline covers both. Keep a script's keys out of long-lived associative arrays of the host, or bound them.

## Host functions and operations

**Host functions.** Everything that a binding does is trusted. Check resources and permissions in D, because arguments come from the script. An `Error` of a host function, such as a failed `assert` or an index out of range, writes itself to stderr and ends the process, because it cannot unwind the frames of Luau. For what a script can cause, use `enforce` or throw an `Exception`. A build without checks, such as one with `releaseMode`, does not detect an invalid index outside `@safe` code. An object that a callback received can be revoked while the callback runs scripts again.

**Abandoned operations.** Cancelling a task does not stop the worker of the host. The operation keeps its place in `RuntimeOptions.maxPending` until the worker answers, so a script cannot start more work than the limit by cancelling. A worker that never answers holds its place, and those in its gates, until the runtime closes. The same holds after a timeout. A binding that fails before `Completion.start` holds nothing.

## Memory

**A full heap.** All contexts of a VM share its heap and its references. A script that uses them up fails with the code `limit`. The runtime then collects its garbage, and the other tasks go on. A script that provokes this again and again does not multiply the cost, because these collections take at most about a tenth of the time. Until the next one, another task can still fail with `limit`. `start` and `load` collect and try once more by themselves. Tasks, contexts and signals always end, however little is left, and also after a cancellation of the VM. A script that catches the error can keep its memory until its context closes, and meanwhile others can fail in its place.

**After closing.** `close` returns every allocation of the VM to the C library, which may keep it for the process.
