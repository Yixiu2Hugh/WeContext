import concurrent.futures
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time


def check(binary, root):
    with subprocess.Popen([binary, str(root)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          text=True) as process:
        def control(command):
            print(command, file=process.stdin, flush=True)
            value = process.stdout.readline().strip()
            assert value
            return value

        port = int(control("start"))
        assert control("conflict") == "occupied"
        tokens = [control(f"grant {index}") for index in range(4)]
        assert len(set(tokens)) == 4 and all(len(token) == 43 for token in tokens)
        directory = root / "auth"
        record, = directory.iterdir()
        assert directory.stat().st_mode & 0o777 == 0o700
        assert record.stat().st_mode & 0o777 == 0o600
        assert not any(token.encode() in record.read_bytes() for token in tokens)

        def connect():
            return socket.create_connection(("127.0.0.1", port), timeout=7)

        def packet(body, token=None, extra="", method="POST", path="/mcp", host=None, length=None):
            data = body if isinstance(body, bytes) else json.dumps(body).encode()
            auth = "" if token is None else f"Authorization: Bearer {token}\r\n"
            return (f"{method} {path} HTTP/1.1\r\nHost: {host or '127.0.0.1:' + str(port)}\r\n"
                    f"{auth}{extra}Content-Type: application/json; charset=utf-8\r\n"
                    "Accept: application/json, text/event-stream\r\n"
                    f"Content-Length: {len(data) if length is None else length}\r\n\r\n").encode() + data

        def request(status, *args, **kwargs):
            with connect() as stream:
                stream.sendall(packet(*args, **kwargs))
                response = stream.makefile("rb").read()
            headers, body = response.split(b"\r\n\r\n", 1)
            assert int(headers.split()[1]) == status
            assert b"access-control-allow-origin" not in headers.lower()
            assert str(root).encode() not in response
            assert not any(token.encode() in response for token in tokens)
            assert f"Content-Length: {len(body)}".encode() in headers
            if status == 200:
                assert b"Content-Type: application/json" in headers
                return json.loads(body)
            assert not body

        ping = dict(jsonrpc="2.0", id=1, method="ping")
        handshake = dict(ping, method="initialize", params=dict(
            clientInfo=dict(name="same-name", version="1"), capabilities={}, protocolVersion=""))
        request(401, ping)
        request(401, ping, "x" * 43)
        for index, version in enumerate(["2025-03-26", "2025-06-18", "2025-11-25", "future"]):
            handshake["params"]["protocolVersion"] = version
            assert control(f"connected {index}") == "false"
            reply = request(200, handshake, tokens[index])
            assert reply["result"]["protocolVersion"] == (version if index < 3 else "2025-11-25")
            assert reply["result"]["serverInfo"]["name"] == "wecontext"
            assert control(f"connected {index}") == "true"
        token = tokens[0]
        request(202, dict(jsonrpc="2.0", method="notifications/initialized"), token)
        request(405, b"", token, method="GET")
        request(404, ping, token, path="/mcp?token=fake")
        request(403, ping, token, "Origin: null\r\n")
        request(403, ping, token, "Origin: https://other.invalid\r\n")
        request(400, ping, token, host="other.invalid")
        for header in ["Content-Length: 1", "Host: localhost", "Transfer-Encoding: chunked",
                       "Authorization: Bearer fake", "MCP-Protocol-Version: unknown", " Origin: null"]:
            request(400, ping, token, header + "\r\n")
        request(413, b"", token, length=65537)
        request(431, ping, token, "X-Test: " + "a" * 17000 + "\r\n")
        print("PASS loopback, conflict, independent handshake, authentication and HTTP validation")

        for body, code in [(b"{", -32700), (b'{"id":1,"\\u0069d":2}', -32700),
                           ([], -32600), (dict(ping, id=True), -32600),
                           (dict(ping, method="resources/write"), -32601),
                           (dict(ping, method="initialize"), -32602)]:
            assert request(200, body, token)["error"]["code"] == code
        tools = request(200, dict(ping, method="tools/list"), token)["result"]["tools"]
        assert {entry["name"] for entry in tools} == {
            "search_conversations", "search_artifacts", "get_conversation_context", "get_recent_activity"}
        call = dict(ping, method="tools/call", params=dict(name="search_conversations"))
        for arguments in [[], None, {"localDirectory": str(root)}]:
            call["params"]["arguments"] = arguments
            assert request(200, call, token)["error"]["code"] == -32602
        call["params"]["arguments"] = {"query": "sample"}
        assert request(200, call, token)["result"]["content"][0]["type"] == "text"
        assert not list((root / "library").iterdir())
        print("PASS JSON-RPC errors, tool API, empty cache read-only and no credentials in responses")

        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            assert all("result" in result for result in pool.map(
                lambda index: request(200, ping, tokens[index % 4]), range(48)))
        with connect() as stream:
            stream.sendall(packet(ping, token))
        with connect() as stream:
            stream.sendall(b"POST /mcp ")
            assert b"408" in stream.recv(256)
        with connect() as stream:
            stream.sendall(packet(ping, token)[:-1])
            time.sleep(0.05)
            port = int(control("switch"))
            try:
                assert not stream.recv(256)
            except ConnectionResetError:
                pass
        assert control("connected 0") == "false"
        assert control("revoke 0") == "ok"
        request(401, ping, token)
        old = tokens[1]
        tokens[1] = control("grant 1")
        request(401, ping, old)
        assert control("stop") == "ok"
        try:
            connect().close()
            raise AssertionError("still listening")
        except ConnectionRefusedError:
            pass
        assert control("restart") == "ok"
        request(401, ping, token)
        request(401, ping, old)
        for item in tokens[1:]:
            assert request(200, ping, item)["result"] == {}
        print("PASS concurrency, disconnect, timeout, switch, stop, rotation, revocation and restart")

        target = root / "outside"
        record.rename(target)
        snapshot = target.read_bytes()
        record.symlink_to(target)
        assert control("revoke 2") == "failed"
        assert control("authorized 2") == "false"
        assert control("start") == "failed"
        assert control("restart") == "failed"
        assert target.read_bytes() == snapshot
        record.unlink()
        os.link(target, record)
        assert control("restart") == "failed"
        record.unlink()
        target.rename(record)
        record.chmod(0o644)
        assert control("restart") == "failed"
        record.chmod(0o600)
        record.write_bytes(snapshot[:-1] + bytes([snapshot[-1] ^ 1]))
        assert control("restart") == "failed"
        assert list(directory.iterdir()) == [record]
        print("PASS unsafe path, hardlink, permissions, corruption and failed save close service")
        process.stdin.close()
        assert process.wait(timeout=4) == 0


with tempfile.TemporaryDirectory() as work:
    check(sys.argv[1], Path(work))
