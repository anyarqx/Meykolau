"""Build and exercise the embedding. Every command first installs what it needs under build/."""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading

import format as formatting
from toolchain import (
    BUILD,
    ENV,
    EXAMPLE,
    EXE,
    JOBS,
    LDC,
    LSP,
    ROOT,
    TOOLS,
    WINDOWS,
    bootstrap,
    dub,
    native,
    report,
    require,
    run,
)

IMPORTS = ["-I" + str(ROOT / "source"), "-I" + str(ROOT / "limits/source"), "-J" + str(ROOT / "std")]


REJECTIONS = {
    "aliases": "Enum aliases need an explicit codec",
    "ambiguous": "Ambiguous Luau overload",
    "codecwire": "echo, parameter value: Codec wire must contain only copied data",
    "collision": "Member name collision",
    "defaultoverlap": "Ambiguous Luau overload",
    "dynamicdefault": "static variable `current` cannot be read at compile time",
    "freeoverloads": "require explicit @Expose",
    "hidden": "Exposed member must be public",
    "lazyarg": "read, parameter n: Unsupported parameter storage",
    "modulealias": "Weight: An alias cannot be published. Put @Expose on Load itself, with @ScriptName",
    "modulecodec": "Load: A type with a codec crosses as its wire type",
    "modulehidden": "units: Exposed member must be public",
    "moduleinstance": "units: A module has no object to use it with. Make it static",
    "moduleinterface": "Load: Scripts cannot use an interface",
    "moduleproperty": "A module publishes only the methods of an object",
    "modulerecord": "Load: The signatures that use a @ScriptRecord describe it",
    "moduletemplate": "same: Scripts cannot choose the arguments of a template",
    "moduleunmarked": "Load: Expected an enum, a @ScriptClass or a @ScriptValue",
    "nestedtransfer": "ambiguousResult, result: Wrap the complete callback result",
    "outarg": "clear, parameter n: Unsupported parameter storage",
    "pointer": "nativePointer, parameter address: Unsupported binding type",
    "propertypair": "Incompatible or unexposed property setter",
    "reference": "modify, parameter value: Unsupported parameter storage",
    "shapereceiver": "The first parameter of a member of a shape is its Part: grow",
    "sharedresult": "Completion payload needs immutable or independent storage",
    "tableoverlap": "Ambiguous Luau overload",
    "twoanswers": "answers only through its Completion",
    "uncoded": "consume, parameter value: Unsupported binding type: Record",
    "unsafevalue": "plain scalar storage",
    "valueoverlap": "Ambiguous Luau overload",
    "variants": "area, parameter shape: Scripts cannot tell these variants apart: Circle, Square",
}


def test(profile):
    """Run every executable check with one of the DUB build types `debug` and `release`."""
    native()
    run("cmake", "--build", BUILD / "desktop", "--target", "allocator_test")
    run(BUILD / "desktop" / ("allocator_test" + EXE), timeout=10)
    dub("test", ROOT / "limits", "unittest")
    dub("test", ROOT, "unittest-release" if profile == "release" else "unittest")
    dub("build", EXAMPLE, profile)
    run(EXAMPLE / ("embedding" + EXE), timeout=15)
    for example in ("binary", "automation"):
        dub("run", ROOT / "examples" / example, profile)
    dub("build", ROOT / "cli", profile)
    cli = ROOT / "cli" / ("meykolau" + EXE)
    check_cli(cli)
    check_confinement(cli)
    check_consumer(profile)


def check_cli(cli):
    project = ROOT / "tests/project"
    run(cli, "--help")
    run(cli, "run", "entry.luau", "--root", project, timeout=15)
    run(cli, "test", "--root", project, timeout=15)
    ENV["LUAU_LSP"] = str(LSP)
    for entry in ("entry.luau", "test_task.luau"):
        run(cli, "check", entry, "--root", project, timeout=30)
    if json.loads(run(cli, "dump-api", "--format", "json", capture_output=True).stdout)["schemaVersion"] != 1:
        raise ValueError("Unexpected CLI API schema")
    check_usage(cli)
    with tempfile.TemporaryDirectory() as fixture:
        entry = Path(fixture) / "entry.luau"
        entry.write_text('task.spawn(function() error("child failure") end)')
        failed = refuse(cli, entry, fixture, "child failure")
        if failed.count("child failure") != 1:
            raise ValueError("Spawned task failure was reported more than once: " + failed)
        entry.write_text("for i = 1, 5000 do print(i) end")
        printed = run(cli, "run", entry.name, "--root", fixture, capture_output=True, timeout=15).stdout
        if printed.splitlines() != [str(i) for i in range(1, 5001)]:
            raise ValueError("The CLI discarded script output")
        entry.write_text("task.wait()\ncoroutine.wrap(function() end)()")
        run(cli, "run", entry.name, "--root", fixture, timeout=10)
        check_simulated_tests(cli)
        (Path(fixture) / "projection.d.luau").write_text('error("analysis stub executed")')
        entry.write_text('assert(not pcall(require,"./projection"))')
        run(cli, "run", entry.name, "--root", fixture, timeout=10)


def check_usage(cli):
    """A wrong command line names its mistake before the help."""
    mistakes = {
        (): "Missing command",
        ("build",): "Unknown command: build",
        ("run", "--root", "."): "Missing ENTRY.luau",
        ("check", "entry.luau"): "Missing --root DIRECTORY",
        ("test",): "Missing --root DIRECTORY",
        ("test", "--root"): "Missing value after --root",
        ("test", "extra", "--root", "."): "Unexpected argument: extra",
        ("run", "entry.luau", "--root", ".", "--limit", "1"): "Unknown option: --limit",
        ("test", "--root", ".", "--limit", "0"): "Expected a positive number of seconds after --limit: 0",
        ("test", "--root", ".", "--limit", "soon"): "Expected a positive number of seconds after --limit: soon",
        ("dump-api", "--format", "xml"): "Unknown format: xml",
    }
    help = run(cli, "--help", capture_output=True).stdout
    for arguments, mistake in mistakes.items():
        result = subprocess.run([cli, *arguments], text=True, capture_output=True, timeout=15)
        if result.returncode != 1 or result.stdout or result.stderr != mistake + "\n\n" + help:
            raise ValueError(f"Unexpected answer to {arguments}: {result.stdout}{result.stderr}")
    if (
        run(cli, "dump-api", capture_output=True).stdout
        != run(cli, "dump-api", "--format", "markdown", capture_output=True).stdout
    ):
        raise ValueError("dump-api does not print Markdown by default")


def check_simulated_tests(cli):
    """Tests run on a clock that jumps, and one that never ends does not stop the others."""
    sources = {
        "test_endless.luau": "while true do task.wait(1) end",
        "test_forever.luau": 'require("@std/signal").new().event:wait()',
        "test_long.luau": "local before = 0 before += task.wait(86400) task.delay(3600, function() before += 1 end)"
        " task.wait(7200) assert(before == 86401)",
        "test_throws.luau": 'error("intended")',
    }
    with tempfile.TemporaryDirectory() as fixture:
        for name, source in sources.items():
            (Path(fixture) / name).write_text(source)
        command = [cli, "test", "--root", fixture, "--limit", "1"]
        result = subprocess.run(command, text=True, capture_output=True, timeout=60)
        expected = [
            "FAIL test_endless.luau",
            "FAIL test_forever.luau",
            "ok   test_long.luau",
            "FAIL test_throws.luau",
            "4 test entries, 3 failed",
        ]
        reasons = ("ran longer than", "waits forever", "intended")
        if result.returncode != 1 or result.stdout.splitlines() != expected:
            raise ValueError("Unexpected test report: " + result.stdout + result.stderr)
        if any(reason not in result.stderr for reason in reasons):
            raise ValueError("Missing test failure reasons: " + result.stderr)

        # Nothing runs until every source compiles.
        for name in ("broken.luau", "test_broken.luau"):
            (Path(fixture) / name).write_text("local =")
        result = subprocess.run(command, text=True, capture_output=True, timeout=60)
        if result.returncode != 1 or result.stdout or result.stderr.count("broken.luau:1:") != 2:
            raise ValueError("Unexpected compilation report: " + result.stdout + result.stderr)


def refuse(cli, entry, root, reason):
    """Require that the CLI fails for this reason and return its report."""
    result = subprocess.run([cli, "run", entry.name, "--root", root], text=True, capture_output=True, timeout=15)
    if result.returncode != 1 or reason not in result.stderr:
        raise ValueError(f"Expected a failure with {reason!r}: {result.stderr}")
    return result.stderr


def check_confinement(cli):
    """A project never reaches a link, a device or a file that changes meanwhile."""
    with tempfile.TemporaryDirectory() as fixture, tempfile.TemporaryDirectory() as elsewhere:
        root, outside = Path(fixture), Path(elsewhere)
        entry = root / "child.luau"
        entry.write_text("")
        link = root / "linked"
        if WINDOWS:
            run("cmd", "/c", "mklink", "/J", link, outside)
        else:
            link.symlink_to(outside, target_is_directory=True)
        try:
            refuse(cli, entry, root, "linked project entry: linked")
        finally:
            if WINDOWS:
                link.rmdir()
            else:
                link.unlink()
        sentinel = outside / "sentinel.luau"
        sentinel.write_text('return "hardlink"')
        hard = root / "source.luau"
        os.link(sentinel, hard)
        entry.write_text('assert(require("./source") == "hardlink")')
        run(cli, "run", entry.name, "--root", root, timeout=10)
        refuse(cli, entry, hard, "Expected regular project file" if WINDOWS else "Cannot open authorized project root")
        if not WINDOWS:
            fifo = root / "unrelated"
            os.mkfifo(fifo)
            refuse(cli, entry, root, "Expected regular file")
            fifo.unlink()
            check_mutation(cli, root, outside)


def copy_package(target):
    """Copy the package as DUB fetches it, without native archives. Only the verified download is reused."""
    shutil.copytree(ROOT, target, ignore=lambda folder, names: {"build", ".git", ".dub"} & set(names))
    (target / "build/tools").mkdir(parents=True)
    shutil.copy2(TOOLS / "luau.tar.gz", target / "build/tools")
    return target


def check_consumer(profile):
    """An application finds the package from a folder of its own, also with spaces in the path."""
    with tempfile.TemporaryDirectory(prefix="Independent embedding consumer ") as directory:
        package = Path(directory) / "application"
        library = copy_package(Path(directory) / "library") if profile == "debug" else ROOT
        (package / "source").mkdir(parents=True)
        (package / "dub.sdl").write_text(f'name "separate"\ndependency "meykolau" path="{library.as_posix()}"\n')
        shutil.copyfile(ROOT / "tests/consumer.d", package / "source/app.d")
        dub("run", package, profile)
        for place in ("function", "sink", "converter"):
            result = subprocess.run([package / ("separate" + EXE), place], text=True, capture_output=True, timeout=30)
            if not result.returncode or any(part not in result.stderr for part in (f"Broken {place}", "app.d(")):
                raise ValueError(f"An Error in a {place} left no report: {result.returncode} {result.stderr}")


def check_single_command():
    """A build without DUB can compile an application together with the library."""
    sources = [*sorted((ROOT / "source").rglob("*.d")), *sorted((ROOT / "limits/source").rglob("*.d"))]
    run(LDC, "-o-", *IMPORTS, ROOT / "tests/consumer.d", *sources)


def check_rejections():
    """Unsupported bindings fail to compile with a message that names the reason."""
    for name, reason in REJECTIONS.items():
        result = subprocess.run(
            [LDC, "-c", *IMPORTS, "-of=" + str(BUILD / (name + ".o")), ROOT / "tests/compilefail" / (name + ".d")],
            capture_output=True,
            text=True,
            timeout=30,
        )
        if result.returncode != 1 or reason not in result.stderr:
            raise ValueError(f"Unexpected compile-fail result for {name}: {result.stderr}")


def check_mutation(cli, root, outside):
    rotating = root / "source.luau"
    sentinel = outside / "synthetic.luau"
    sentinel.write_text('return "outside"')
    (root / "child.luau").write_text('assert(require("./source") == "inside")')
    stopping = threading.Event()
    errors = []

    def rotate():
        try:
            while not stopping.is_set():
                fresh = outside / "next"
                fresh.write_text('return "inside"')
                fresh.replace(rotating)
                fresh.symlink_to(sentinel)
                fresh.replace(rotating)
        except Exception as error:
            errors.append(error)

    rotating.unlink()
    rotating.write_text('return "inside"')
    worker = threading.Thread(target=rotate)
    worker.start()
    try:
        for _ in range(12):
            result = subprocess.run(
                [cli, "run", "child.luau", "--root", root], capture_output=True, text=True, timeout=10
            )
            if result.returncode and (
                result.returncode != 1
                or not any(
                    reason in result.stderr
                    for reason in ("linked project entry", "Project entry changed during snapshot")
                )
            ):
                raise ValueError("Unexpected result during project rotation: " + result.stderr)
    finally:
        stopping.set()
        worker.join(5)
    if worker.is_alive() or errors:
        raise ValueError(f"Project rotation failed: {errors}")


def check_definitions():
    """The generated declarations accept the example, reject misuse and never vary."""
    definitions = BUILD / "example.d.luau"
    with definitions.open("w") as out:
        run(EXAMPLE / ("embedding" + EXE), "definitions", stdout=out)
    analyzer = [
        LSP,
        "analyze",
        "--flag:LuauSolverV2=true",
        "--platform=standard",
        "--definitions=@host=" + str(definitions),
    ]
    run(*analyzer, EXAMPLE / "consumer.luau")
    diagnostic = reject(analyzer, ROOT / "tests/analysis/negative.luau", [*range(2, 15), 17, 19, 20])
    for reason in ("read-only", "missing", "sample", "overload"):
        if reason not in diagnostic.lower():
            raise ValueError("Wrong diagnostic reason: " + diagnostic)
    editor_docs = BUILD / "editor-docs.json"
    with editor_docs.open("w", encoding="utf-8") as out:
        run(EXAMPLE / ("embedding" + EXE), "editor-docs", stdout=out)
    run(
        sys.executable,
        ROOT / "tools/editor.py",
        LSP,
        definitions,
        EXAMPLE / "consumer.luau",
        editor_docs,
        "embedding",
        timeout=15,
    )
    for format, filename in [("json", "api.json"), ("markdown", "reference.md")]:
        first = run(EXAMPLE / ("embedding" + EXE), format, capture_output=True).stdout
        second = run(EXAMPLE / ("embedding" + EXE), format, capture_output=True).stdout
        if first != second:
            raise ValueError("Nondeterministic " + filename)
        (BUILD / filename).write_text(first, encoding="utf-8")
    schema = json.loads((BUILD / "api.json").read_text())
    if "@global/Counter" not in {item["id"] for item in schema["types"]}:
        raise ValueError("Missing Counter schema")


def check_projection(profile):
    """The workspace that a runtime describes satisfies the analyzer and the editor."""
    app = ROOT / "examples/automation"
    dub("build", app, profile)
    projection = json.loads(run(app / ("automation" + EXE), "projection", capture_output=True).stdout)
    analyzer = [LSP, "analyze", "--flag:LuauSolverV2=true", "--platform=standard"]
    run(*analyzer, *sorted((ROOT / "std").glob("*.luau")))
    with tempfile.TemporaryDirectory(dir=BUILD) as directory:
        workspace = Path(directory)
        for name, source in projection.items():
            target = workspace / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(source, encoding="utf-8")
        checked = [*analyzer, "--definitions=@host=" + str(workspace / "api.d.luau")]
        run(*checked, *sorted((workspace / "project").rglob("*.luau")))
        run(
            sys.executable,
            ROOT / "tools/editor.py",
            LSP,
            workspace / "api.d.luau",
            workspace / "project/main.luau",
            workspace / "api-docs.json",
            "automation",
            timeout=15,
        )
        bad = workspace / "modulesNegative.luau"
        shutil.copyfile(ROOT / "tests/analysis" / bad.name, bad)
        diagnostic = reject(checked, bad, (4, 5, 6))
        if "Unknown require" in diagnostic:
            raise ValueError("Unexpected module diagnostics: " + diagnostic)
    binary = ROOT / "examples/binary"
    dub("build", binary, profile)
    definitions = BUILD / "binary.d.luau"
    with definitions.open("w", encoding="utf-8") as out:
        run(binary / ("binary" + EXE), "definitions", stdout=out)
    run(*analyzer, "--definitions=@host=" + str(definitions), binary / "process.luau")


def reject(analyzer, file, lines):
    """Require a diagnostic on each of these lines and return the report."""
    result = subprocess.run([*analyzer, file], text=True, capture_output=True, timeout=30)
    diagnostic = result.stdout + result.stderr
    if result.returncode != 1 or any(f"{file.name}({line}," not in diagnostic for line in lines):
        raise ValueError(f"Missing intended diagnostics of {file.name}: {diagnostic}")
    return diagnostic


def sanitize():
    if WINDOWS:
        raise ValueError("The instrumented native harness requires Linux and Clang")
    require("clang", "clang++")
    dest = BUILD / "meykolau-sanitize"
    # The listed upstream functions convert a number to int before they check its range.
    # Every other check, and every other function, covers upstream too.
    ignored = ROOT / "tests/sanitize.ignore"
    run(
        "cmake",
        "-G",
        "Ninja",
        "-S",
        ROOT,
        "-B",
        dest,
        "-DCMAKE_BUILD_TYPE=Debug",
        "-DCMAKE_CXX_COMPILER=clang++",
        "-DCMAKE_C_COMPILER=clang",
        f'-DCMAKE_CXX_FLAGS=-fsanitize=address,undefined -fno-omit-frame-pointer -fsanitize-ignorelist="{ignored}"',
    )
    run("cmake", "--build", dest, "--target", "meyko_bridge", "allocator_test", JOBS, timeout=900)
    ENV["UBSAN_OPTIONS"] = "halt_on_error=1"
    run(dest / "allocator_test", timeout=30)
    run(
        LDC,
        "-unittest",
        "-d-version=MeykolauTests",
        "-main",
        "-g",
        "-gcc=clang++",
        "-Xcc=-fsanitize=address,undefined",
        *IMPORTS,
        "-of=" + str(dest / "host-tests"),
        *sorted((ROOT / "source/meykolau").glob("*.d")),
        *sorted((ROOT / "limits/source/meykolau").glob("*.d")),
        "-L-L" + str(dest / "lib"),
        *[
            "-L-l" + n
            for n in ("meyko_bridge", "Luau.Compiler", "Luau.Ast", "Luau.Bytecode", "Luau.VM", "Luau.Common", "stdc++")
        ],
    )
    # Without optimization a level of native recursion takes a hundred times more stack than in an application.
    import resource

    _, most = resource.getrlimit(resource.RLIMIT_STACK)
    wanted = 64 << 20
    resource.setrlimit(resource.RLIMIT_STACK, (wanted if most == resource.RLIM_INFINITY else min(wanted, most), most))
    run(dest / "host-tests", timeout=300)


def unit():
    """The fast loop while editing: formatting and the unit tests of both packages."""
    formatting.apply(write=False)
    native()
    dub("test", ROOT / "limits", "unittest")
    dub("test", ROOT, "unittest")


def verify():
    run(sys.executable, ROOT / "tools/test_dev.py")
    test("debug")
    check_single_command()
    check_rejections()
    check_definitions()
    check_projection("debug")
    test("release")
    if (
        run(EXAMPLE / ("embedding" + EXE), "definitions", capture_output=True).stdout
        != (BUILD / "example.d.luau").read_text()
    ):
        raise ValueError("Profile-dependent API projection")


def bench():
    native()
    run("cmake", "--build", BUILD / "desktop", "--target", "direct_calls")
    run(BUILD / "desktop" / ("direct_calls" + EXE))
    dub("run", ROOT / "benchmarks", "release")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for name, action, purpose in (
        ("native", native, "build the archives that an application links"),
        ("bootstrap", bootstrap, "install the pinned compiler and language server"),
        ("unit", unit, "check the format and run the unit tests, while editing"),
        ("verify", verify, "run every test in both profiles"),
        ("sanitize", sanitize, "run the tests over an instrumented native side"),
        ("bench", bench, "print current costs"),
    ):
        commands.add_parser(name, help=purpose).set_defaults(action=action)
    format_command = commands.add_parser("format", help="format every source in place")
    format_command.add_argument("--check", action="store_true", help="only report what is not formatted")
    format_command.set_defaults(action=lambda: formatting.apply(write=not options.check))
    options = parser.parse_args()
    action = options.action
    if action is not native:
        bootstrap()
    action()


if __name__ == "__main__":
    report(main)
