# Security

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

**Messages.** Scripts never see the text of a host exception, a path of the host or an address.

## How strict each limit is

| Limit | Kind | Detail |
| --- | --- | --- |
| Heap, `Limits.vmBytes` | Strict | An allocation above it fails inside the script |
| Counts and sizes in `Limits`, `RuntimeOptions` and `ModuleLimits` | Strict | Checked before the work |
| Deadline of a call, `Limits.deadline` and `StepBudget.perResume` | Cooperative | See below |
| Time of a conversion | Cooperative | At most the execution limit again, counted from its first few hundred entries |
| `StepBudget.elapsed` | Approximate | Stops admissions. The task that runs, native callbacks and cleanup finish |
| Compilation | Size only | See below |
| Rates in `meykolau.limits` | Exact | On the clock that the caller passes |

**Deadline.** Luau checks it at calls, at loops and inside pattern matching. Upstream warns that [one long library call](https://luau.org/sandbox/) escapes that check, and a few lines of script are enough to do it for minutes. Meykolau therefore also checks it whenever the heap grows, while a chunk loads, and inside `string.find`, `string.split` and `table.sort`. Library calls that remain do work in proportion to the heap, so a smaller heap also means a more precise deadline. The time ends the outermost call even if the script catches the error. A native callback runs to its end. Bound its work, or answer through a `Completion`.

**Compilation.** Time and memory grow in proportion to the source and use the memory of the process, outside every VM. Nothing interrupts it. Bound the source with `CompileOptions.maxSourceBytes` and `Limits.sourceBytes`. `compile` needs no VM, so a worker thread or a separate process can run it.

**Colliding keys.** Scripts can construct texts and numbers that collide in the hash tables of Luau and of D. Both only cost time, and the deadline covers both. Keep a script's keys out of long-lived associative arrays of the host, or bound them.

**Host functions.** Everything that a binding does is trusted. Check resources and permissions in D, because arguments come from the script. An object that a callback received can be revoked while the callback runs scripts again.

**After closing.** `close` returns every allocation of the VM to the C library, which may keep it for the process.
