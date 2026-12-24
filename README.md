# Meykolau

Meykolau embeds [Luau](https://luau.org) in D applications. D provides the native implementation, Luau the programmable part.

- **`VM`** is one isolated Luau state with typed bindings, resource ceilings and execution deadlines.
- **`Runtime`** adds managed tasks, modules, signals, external completions and an ownership tree that retires everything a script started.
- **`meykolau:limits`** is exact rate limiting for any D program. It needs neither Luau nor a C++ compiler.

```d
import meykolau;

int increment(int value) { return value + 1; }

void main()
{
    auto vm = new VM;
    scope(exit) vm.close();
    vm.registerFunction!increment();
    auto answer = vm.execute!int("return increment(41)", "demo.luau");
    assert(answer == 42);
}
```

## Add it to an application

An application needs LDC, DUB, Python 3.12 or later, CMake, Ninja and a C++ compiler. On Windows use an x64 MSVC developer shell.

1. Add `dependency "meykolau" version="VERSION"` to the application's `dub.sdl`, or `dependency "meykolau" path="../Meykolau"` for a local checkout.
2. Build the native archives once in the package directory that DUB links. For a registry dependency, `dub fetch meykolau@VERSION` downloads that directory and `dub list` shows where it is.

   ```sh
   python3 tools/dev.py native
   ```

3. Run `dub run --compiler=ldc2` from the application.

Step 2 downloads the pinned Luau source, verifies it and compiles it with the C++ compiler of the system. Repeat it after an update of the package. Both D profiles link the same optimized archives, and DUB rebuilds when they change.

## Documentation

- [Guide](docs/guide.md): bindings, ownership, tasks, modules, signals, limits and tools, by task.
- [Security](docs/security.md): what a script can and cannot do, and what remains for the host.
- [Native boundary](docs/boundary.md): the audited contract between D, the C++ bridge and Luau.
- The [embedding](examples/embedding/source/app.d), [binary](examples/binary/source/app.d) and [automation](examples/automation/source/app.d) examples run in every verification.

## Develop the library

Each command first installs what it needs below `build`.

| Command | Purpose |
| --- | --- |
| `python3 tools/dev.py verify` | Run every test in both profiles, the examples, the CLI and the analyzer checks |
| `python3 tools/dev.py sanitize` | Run the tests over a native side built with ASan and UBSan. It needs Linux and Clang |
| `python3 tools/dev.py bench` | Print current costs |
| `python3 tools/dev.py bootstrap` | Only install the pinned LDC, DUB and Luau LSP |

The pinned toolchain covers Linux x86-64, Linux ARM64 and Windows x64. The Windows installation also needs 7-Zip.

See [LICENSE](LICENSE).
