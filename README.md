# Meykolau

[![Checks](https://github.com/anyarqx/Meykolau/actions/workflows/checks.yml/badge.svg?branch=main)](https://github.com/anyarqx/Meykolau/actions/workflows/checks.yml)
[![DUB](https://img.shields.io/dub/v/meykolau.svg)](https://code.dlang.org/packages/meykolau)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Meykolau embeds [Luau](https://luau.org) in D applications. D provides the native implementation, Luau the programmable part.

[Guide](docs/guide.md) · [Security](docs/security.md) · [Examples](#examples) · [Add it to an application](#add-it-to-an-application)

> [!WARNING]
> **Meykolau is unstable.** It is made first of all for Meyko, and Meyko's needs decide what it does. Anything can change, break or disappear at any moment, in any version and without notice. Read [Project status](#project-status) before you depend on it.

## What it offers

- **Typed bindings.** Functions, classes, records, enums and unions cross from plain D declarations. A type that cannot cross stops the compilation and says why.
- **Tasks.** Scripts wait, start work and listen to signals without blocking the host, which decides how much runs in each step.
- **Ownership.** Closing a context ends every task, listener, timer and object of its scripts.
- **Limits.** Each VM has a memory ceiling and an execution deadline, and sees only what the host grants.
- **Work outside the VM.** A binding can answer later from another thread, with time limits, cancellation and queues.
- **Modules and tools.** Projects with imports, JSON, declarations for the editor, and a command line that runs, tests and checks scripts.

| Part | Use it for |
| --- | --- |
| `VM` | One isolated Luau state with typed bindings, limits and deadlines |
| `Runtime` | A `VM` with tasks, modules, signals, external operations and ownership |
| `meykolau:limits` | Exact rate limiting for any D program, without Luau or a C++ compiler |

## A first look

Call Luau from D, and D from Luau:

```d
import meykolau;

int increment(int value) { return value + 1; }

void main()
{
    auto vm = new VM;
    scope(exit) vm.close();

    vm.registerFunction!increment();
    int answer = vm.execute!int("return increment(41)", "demo.luau");
    assert(answer == 42);
}
```

Run a script that waits, on a clock that the host controls:

```d
import core.time : msecs;
import meykolau;
import std.stdio : writeln;

void announce(string text) { writeln(text); }

void main()
{
    auto runtime = new Runtime;
    scope(exit) runtime.close();
    runtime.vm.registerFunction!announce();

    auto app = runtime.context.child(); // closing it ends everything that its scripts started
    app.start(q{
        for count = 3, 1, -1 do
            announce(`{count}...`)
            task.wait(1)
        end
        announce("Liftoff")
    }, "countdown.luau");

    double seconds = 0; // this clock is simulated, so the program ends at once
    while (runtime.step(seconds, StepBudget(64, 8.msecs)).pending)
        seconds += 1;
}
```

## Project status

- **Made for Meyko first.** Other applications can use Meykolau, but its direction and priorities follow Meyko.
- **No stable API.** Names, behavior, limits and requirements can change in any version, also in a small one. There are no compatibility layers for what is removed.
- **Pin an exact version.** Use `version="==VERSION"`, not a range such as `~>`, and test your application before each update.
- **`main` moves.** It can differ from the last published version, and its documentation describes `main`. Read the documentation of the version that you use.
- **Hostile code needs more than this library.** Run it in a separate process with limits of the operating system. [Security](docs/security.md) tells what is guaranteed and what is not.

## Platforms

| System | Architecture |
| --- | --- |
| Linux | x86-64, ARM64 |
| Windows | x64 |

The automatic checks run on these three. LDC is the only supported D compiler. Scripts run in the Luau interpreter, because the package does not include the native code generator of Luau.

## Add it to an application

An application needs:

- LDC 1.43 or later, and DUB
- Python 3.12 or later, CMake and Ninja
- A C++ compiler. On Windows, use an x64 MSVC developer shell

1. Add the dependency to the `dub.sdl` of the application, from the registry or from a local checkout:

   ```sdl
   dependency "meykolau" version="==VERSION"
   ```

   ```sdl
   dependency "meykolau" path="../Meykolau"
   ```

2. Run the application:

   ```sh
   dub run --compiler=ldc2
   ```

The first build takes longer, because it downloads the pinned Luau source, verifies it and compiles it with the C++ compiler of the system. DUB repeats this only when the package changes. Both D profiles link the same optimized archives. The build calls Python as `python3`, or as `python` on Windows.

An application that needs only rate limiting depends on `meykolau:limits`, which needs neither Python nor a C++ compiler.

## Documentation

| Document | Read it to |
| --- | --- |
| [Guide](docs/guide.md) | Learn the API by task: bindings, ownership, tasks, modules, signals and tools |
| [Security](docs/security.md) | Know what a script can and cannot do, and what remains for the host |
| [Native boundary](docs/boundary.md) | Review the contract between D, the C++ bridge and Luau |

### Examples

Each one is a complete host. Run it from a checkout with `dub run --root=examples/NAME --compiler=ldc2`.

| Example | Shows |
| --- | --- |
| [embedding](examples/embedding/source/app.d) | Functions, classes, records, enums, unions and capabilities in one `VM` |
| [binary](examples/binary/source/app.d) | Buffers that D and Luau read and write |
| [automation](examples/automation/source/app.d) | A `Runtime` with modules, signals and sensors that answer from other threads |

## Develop the library

Each command first installs what it needs below `build`.

| Command | Purpose |
| --- | --- |
| `python3 tools/dev.py format` | Format every D, C++, Luau and Python source in place, including the fixtures that must fail. `--check` only reports |
| `python3 tools/dev.py unit` | Check the format and run the unit tests, for a fast loop while editing |
| `python3 tools/dev.py verify` | Run every test in both profiles, the examples, the CLI and the analyzer checks |
| `python3 tools/dev.py sanitize` | Run the tests over a native side built with ASan and UBSan. It needs Linux and Clang |
| `python3 tools/dev.py native` | Only build the native archives, for a program that links them without DUB |
| `python3 tools/dev.py bench` | Print current costs |
| `python3 tools/dev.py bootstrap` | Only install the pinned LDC, DUB and Luau LSP |

The pinned toolchain covers the platforms above. The Windows installation also needs 7-Zip.

## License

Meykolau uses the [MIT license](LICENSE). It links Luau, which has [its own MIT license](https://github.com/luau-lang/luau/blob/658989e5a686c2983fc47bbf28c20a4733aef232/LICENSE.txt) and includes code of [Lua](https://github.com/luau-lang/luau/blob/658989e5a686c2983fc47bbf28c20a4733aef232/lua_LICENSE.txt). An application that ships the library also ships those notices.
