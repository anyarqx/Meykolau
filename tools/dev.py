"""Build and exercise the embedding using its local toolchain."""
from toolchain import *


def build(profile):
    native()
    dub("build", EXAMPLE, "release" if profile == "release" else "debug")


def test(profile):
    build(profile)
    run("cmake", "--build", BUILD / "desktop", "--target", "allocator_test")
    run(BUILD / "desktop" / ("allocator_test" + EXE), timeout=10)
    dub("test", LIB, "unittest-release" if profile == "release" else "unittest")
    run(EXAMPLE / ("embedding" + EXE), timeout=15)
    for example in ("binary", "automation"):
        dub("run", LIB / "examples" / example, "release" if profile == "release" else "debug")
    dub("build", LIB / "cli", "release" if profile == "release" else "debug")
    cli = LIB / "cli" / ("meykolau" + EXE)
    project = LIB / "tests/project"
    run(cli, "--help")
    run(cli, "run", "entry.luau", "--root", project, timeout=15)
    run(cli, "test", "--root", project, timeout=15)
    ENV["LUAU_LSP"] = str(LSP)
    run(cli, "check", "entry.luau", "--root", project, timeout=30)
    run(cli, "check", "test_task.luau", "--root", project, timeout=30)
    if json.loads(run(cli, "dump-api", "--format", "json", capture_output=True).stdout)["schemaVersion"] != 1:
        raise ValueError("Unexpected CLI API schema")
    with tempfile.TemporaryDirectory(prefix="Independent embedding consumer ") as independent:
        package = Path(independent)
        (package / "dub.sdl").write_text('name "separate"\ndependency "meykolau" path="' +
                                         LIB.as_posix() + '"\n')
        (package / "source").mkdir()
        (package / "source/app.d").write_text(
            'import meykolau; import std.exception : enforce; void main() { auto vm = new VM; '
            'scope(exit) vm.close(); vm.registerDelegate("bytes", () => transfer(vm.newBuffer(8))); '
            'enforce(vm.execute!int("return buffer.len(bytes())","consumer") == 8); }')
        subprocess.run([DUB, "run", "--compiler=" + str(LDC), "--skip-registry=all",
                        "--build=" + ("release" if profile == "release" else "debug")],
                       cwd=package, env=ENV, check=True, timeout=120)
    with tempfile.TemporaryDirectory() as fixture:
        target = Path(fixture) / "child.luau"
        target.write_text('task.spawn(function() error("child failure") end)')
        child = subprocess.run([cli, "run", target.name, "--root", fixture], text=True, capture_output=True, timeout=15)
        if child.returncode != 1 or child.stderr.count("child failure") != 1:
            raise ValueError("Spawned task failure was not reported exactly once: " + child.stderr)
        (Path(fixture) / "projection.d.luau").write_text('error("analysis stub executed")')
        target.write_text('assert(not pcall(require,"./projection"))')
        run(cli, "run", target.name, "--root", fixture, timeout=10)
        with tempfile.TemporaryDirectory() as outside:
            link = Path(fixture) / "linked"
            if WINDOWS:
                run("cmd", "/c", "mklink", "/J", link, outside)
            else:
                link.symlink_to(outside, target_is_directory=True)
            try:
                linked = subprocess.run([cli, "run", target.name, "--root", fixture], text=True, capture_output=True, timeout=10)
                if linked.returncode != 1 or "linked project entry" not in linked.stderr:
                    raise ValueError("Project confinement failure: " + linked.stderr)
            finally:
                if WINDOWS:
                    link.rmdir()
                else:
                    link.unlink()
            root = Path(fixture)
            sentinel = Path(outside) / "sentinel.luau"
            sentinel.write_text('return "hardlink"')
            hard = root / "source.luau"
            os.link(sentinel, hard)
            target.write_text('assert(require("./source") == "hardlink")')
            run(cli, "run", target.name, "--root", fixture, timeout=10)
            regular = subprocess.run([cli, "run", target.name, "--root", hard],
                                     capture_output=True, text=True, timeout=10)
            reason = "Expected regular project file" if WINDOWS else "Cannot open authorized project root"
            if regular.returncode != 1 or reason not in regular.stderr:
                raise ValueError("File accepted as project root: " + regular.stderr)
            if not WINDOWS:
                fifo = root / "unrelated"
                os.mkfifo(fifo)
                special = subprocess.run([cli, "run", target.name, "--root", fixture],
                                         capture_output=True, text=True, timeout=10)
                if special.returncode != 1 or "Expected regular file" not in special.stderr:
                    raise ValueError("Nonregular entry accepted: " + special.stderr)
                fifo.unlink()
                check_mutation(cli, root, Path(outside))
    if profile == "release":
        return
    for name, expected in [("nestedtransfer","Wrap the complete callback result"),
                           ("freeoverloads","require explicit @Expose"), ("codecwire","Codec wire must contain only copied data"),
                           ("pointer", "Unsupported"), ("reference", "Unsupported parameter storage"),
                           ("collision","Member name collision"), ("uncoded","Unsupported binding type"),
                           ("tableoverlap","Ambiguous Luau overload"), ("defaultoverlap","Ambiguous Luau overload"),
                           ("dynamicdefault","static variable `current` cannot be read at compile time"), ("lazyarg","Unsupported parameter storage"),
                           ("outarg","Unsupported parameter storage"), ("hidden","Exposed member must be public"), ("propertypair","Incompatible or unexposed property setter"),
                           ("aliases","Enum aliases need an explicit codec"), ("ambiguous","Ambiguous Luau overload"), ("unsafevalue","plain scalar storage")]:
        source = LIB / "tests/compilefail" / (name + ".d")
        args = [LDC, "-c", "-I" + str(LIB / "source"), "-J" + str(LIB / "std"),
                "-of=" + str(BUILD / (name + ".o")), source]
        result = subprocess.run(args, capture_output=True, text=True, timeout=30)
        if result.returncode != 1 or expected not in result.stderr:
            raise ValueError(f"Unexpected compile-fail result for {name}: {result.stderr}")


def check_mutation(cli, root, outside):
    import threading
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
            result = subprocess.run([cli, "run", "child.luau", "--root", root],
                                    capture_output=True, text=True, timeout=10)
            if result.returncode and (result.returncode != 1 or not any(reason in result.stderr for reason in
                    ("linked project entry", "Project entry changed during snapshot"))):
                raise ValueError("Unexpected result during project rotation: " + result.stderr)
    finally:
        stopping.set()
        worker.join(5)
    if worker.is_alive() or errors:
        raise ValueError(f"Project rotation failed: {errors}")


def check():
    definitions = BUILD / "example.d.luau"
    with definitions.open("w") as out:
        run(EXAMPLE / ("embedding" + EXE), "definitions", stdout=out)
    args = [LSP, "analyze", "--flag:LuauSolverV2=true", "--platform=standard", "--definitions=@host=" + str(definitions)]
    fixtures = LIB / "tests/analysis"
    run(*args, EXAMPLE / "consumer.luau")
    bad = subprocess.run([*args, fixtures / "negative.luau"], text=True,
                         capture_output=True, timeout=30)
    diagnostic = bad.stdout + bad.stderr
    if bad.returncode != 1 or any(f"negative.luau({line}," not in diagnostic for line in range(2,14)):
        raise ValueError("Missing intended analyzer diagnostics: " + diagnostic)
    for reason in ("read-only", "missing", "sample", "overload"):
        if reason not in diagnostic.lower():
            raise ValueError("Wrong diagnostic reason: " + diagnostic)
    print(diagnostic)
    editor_docs = BUILD / "editor-docs.json"
    with editor_docs.open("w", encoding="utf-8") as out:
        run(EXAMPLE / ("embedding" + EXE), "editor-docs", stdout=out)
    run(sys.executable, ROOT / "tools/editor.py", LSP, definitions, EXAMPLE / "consumer.luau",
        editor_docs, "embedding", timeout=15)
    for format, filename in [("json", "api.json"), ("markdown", "reference.md")]:
        first = run(EXAMPLE / ("embedding" + EXE), format, capture_output=True).stdout
        second = run(EXAMPLE / ("embedding" + EXE), format, capture_output=True).stdout
        if first != second:
            raise ValueError("Nondeterministic " + filename)
        (BUILD / filename).write_text(first, encoding="utf-8")
    schema = json.loads((BUILD / "api.json").read_text())
    if "@global/Counter" not in {item["id"] for item in schema["types"]}:
        raise ValueError("Missing Counter schema")



def check_runtime(profile):
    package = LIB / "examples/automation"
    dub("build", package, "release" if profile == "release" else "debug")
    app = package / ("automation" + EXE)
    projection = json.loads(run(app, "projection", capture_output=True).stdout)
    dest = install_projection(projection)
    check_projection(profile, dest)


def install_projection(projection, name="analysis"):
    # A fresh sibling workspace avoids mixing catalogs. Only swap a fixed,
    # tool-owned destination.
    if name not in ("analysis",):
        raise ValueError("Unknown projection workspace")
    dest = BUILD / name
    with tempfile.TemporaryDirectory(dir=BUILD) as workspace:
        fresh = Path(workspace) / "analysis"
        write_projection(fresh, projection)
        if dest.is_symlink():
            raise ValueError("Analysis destination is a symlink")
        previous = None
        if dest.exists():
            marker = dest / ".meyko-projection"
            if marker.is_symlink() or not marker.is_file():
                raise ValueError("Unmanaged projection directory")
            previous = Path(workspace) / "previous"
            dest.rename(previous)
        try:
            fresh.rename(dest)
        except OSError:
            if not dest.exists() and previous is not None:
                previous.rename(dest)
            raise
    return dest


def write_projection(dest, projection):
    dest.mkdir()
    (dest / ".meyko-projection").touch()
    for name, source in projection.items():
        target = dest / name
        if not target.resolve().is_relative_to(dest.resolve()):
            raise ValueError("Projection path escapes workspace")
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(source, encoding="utf-8")


def check_projection(profile, dest):
    analyzer = [LSP, "analyze", "--flag:LuauSolverV2=true", "--platform=standard"]
    run(*analyzer, *sorted((LIB / "std").glob("*.luau")))
    analyzer.append("--definitions=@host=" + str(dest / "api.d.luau"))
    run(*analyzer, *sorted((dest / "project").rglob("*.luau")))
    binary = LIB / "examples/binary"
    dub("build", binary, "release" if profile == "release" else "debug")
    binary_defs = BUILD / "binary.d.luau"
    with binary_defs.open("w", encoding="utf-8") as out:
        run(binary / ("binary" + EXE), "definitions", stdout=out)
    run(LSP, "analyze", "--platform=standard", "--flag:LuauSolverV2=true",
        "--definitions=@host=" + str(binary_defs), binary / "process.luau")
    run(sys.executable, ROOT / "tools/editor.py", LSP, dest / "api.d.luau", dest / "project/main.luau",
        dest / "api-docs.json", "automation", timeout=15)
    bad = dest / "modulesNegative.luau"
    shutil.copyfile(LIB / "tests/analysis" / bad.name, bad)
    result = subprocess.run([*analyzer, bad], text=True, capture_output=True, timeout=30)
    diagnostic = result.stdout + result.stderr
    if result.returncode != 1 or any(f"{bad.name}({line}," not in diagnostic for line in (4,5,6)) or "Unknown require" in diagnostic:
        raise ValueError("Unexpected module or signal diagnostics: " + diagnostic)
    print(diagnostic)


def sanitize():
    if WINDOWS:
        raise ValueError("The instrumented native harness requires Linux and Clang")
    dest = BUILD / "meykolau-sanitize"
    run("cmake", "-G", "Ninja", "-S", LIB, "-B", dest, "-DCMAKE_BUILD_TYPE=Debug",
        "-DCMAKE_CXX_COMPILER=clang++", "-DCMAKE_C_COMPILER=clang",
        "-DCMAKE_CXX_FLAGS=-fsanitize=address,undefined -fno-omit-frame-pointer")
    run("cmake", "--build", dest, "--target", "meyko_bridge", "allocator_test", "-j4", timeout=900)
    ENV["UBSAN_OPTIONS"] = "halt_on_error=1"
    run(dest / "allocator_test", timeout=30)
    run(LDC, "-unittest", "-d-version=MeykolauTests", "-main", "-g", "-gcc=clang++", "-Xcc=-fsanitize=address,undefined",
        "-I" + str(LIB / "source"), "-J" + str(LIB / "std"), "-of=" + str(dest / "host-tests"),
        *sorted((LIB / "source/meykolau").glob("*.d")), "-L-L" + str(dest / "lib"),
        *["-L-l" + n for n in ("meyko_bridge","Luau.Compiler","Luau.Ast","Luau.Bytecode",
                                "Luau.VM","Luau.Common","stdc++")])
    run(dest / "host-tests", timeout=160)

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["bootstrap", "native", "verify", "sanitize", "bench"])
    opts = parser.parse_args()
    if opts.command == "bootstrap":
        bootstrap()
    elif opts.command == "native":
        prepare_source()
        native()
    elif opts.command == "sanitize":
        sanitize()
    elif opts.command == "bench":
        native()
        run("cmake", "--build", BUILD / "desktop", "--target", "direct_calls")
        run(BUILD / "desktop" / ("direct_calls" + EXE))
        dub("run", LIB / "benchmarks", "release")
    else:
        run(sys.executable, ROOT / "tools/test_dev.py")
        test("development")
        check()
        check_runtime("development")
        test("release")
        if run(EXAMPLE / ("embedding" + EXE), "definitions", capture_output=True).stdout != (BUILD / "example.d.luau").read_text():
            raise ValueError("Profile-dependent API projection")


if __name__ == "__main__":
    main()
