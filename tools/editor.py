"""Exercise generated definitions over JSON-RPC. Caller supplies an external timeout."""
import json
from pathlib import Path
import subprocess
import sys


def main(executable, definitions, fixture, documentation, scenario):
    file = Path(fixture).resolve()
    uri = file.as_uri()
    root = (Path(definitions).parent if scenario != "embedding" else file.parent).resolve().as_uri()
    text = file.read_text()
    server = subprocess.Popen([executable, "lsp", "--stdio", "--flag:LuauSolverV2=true",
                               "--definitions=@host=" + str(Path(definitions).resolve()),
                               "--documentation", documentation],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    def send(method, params, number=None):
        packet = {"jsonrpc": "2.0", "method": method, "params": params}
        if number is not None:
            packet["id"] = number
        data = json.dumps(packet).encode()
        server.stdin.write(f"Content-Length: {len(data)}\r\n\r\n".encode() + data)
        server.stdin.flush()

    def receive(number):
        while True:
            headers = {}
            while True:
                line = server.stdout.readline()
                if not line:
                    raise RuntimeError("LSP exited before response")
                if line == b"\r\n":
                    break
                key, value = line.decode().split(":", 1)
                headers[key.lower()] = value.strip()
            msg = json.loads(server.stdout.read(int(headers["content-length"])))
            if msg.get("id") == number and "method" not in msg:
                if "error" in msg:
                    raise RuntimeError(msg["error"])
                return msg["result"]

    try:
        send("initialize", {"processId": None, "rootUri": root, "capabilities": {},
                            "workspaceFolders": [{"uri": root, "name": "fixture"}]}, 1)
        receive(1)
        send("initialized", {})
        send("workspace/didChangeConfiguration", {"settings": {"luau-lsp": {
            "platform": {"type": "standard"}, "types": {"roblox": False}}}})
        send("textDocument/didOpen", {"textDocument": {
            "uri": uri, "languageId": "luau", "version": 1, "text": text}})
        probes = [
            ("counter:increment", "increment", ("Counter", "number", "Adds a signed amount")),
            ("local batch = calibrated", "calibrated", ("readings", "number", "unit")),
            ("add(counter.value)", "value", ("number",)),
            ('createDevice("Sensor"):sample', "sample", ("Sensor", "number")),
        ] if scenario == "embedding" else [
            ("devices.Storage.new", "Storage", ("new", "Storage")),
            ("storage.capacity", "capacity", ("number",)),
        ]
        for request, (needle, member, expected) in enumerate(probes, start=2):
            line, source = next((i, s) for i, s in enumerate(text.splitlines()) if needle in s)
            send("textDocument/hover", {"textDocument": {"uri": uri}, "position": {
                "line": line, "character": source.index(member, source.index(needle)) + min(1, len(member) - 1)}}, request)
            rendered = json.dumps(receive(request))
            if any(token not in rendered for token in expected):
                raise ValueError(f"Unexpected hover for {member}: {rendered}")
            print(rendered)
        send("shutdown", None, 99)
        receive(99)
        send("exit", None)
        if server.wait(timeout=3):
            raise RuntimeError("LSP shutdown failed")
    finally:
        if server.poll() is None:
            server.kill()
            server.wait()


if __name__ == "__main__":
    main(*sys.argv[1:])
