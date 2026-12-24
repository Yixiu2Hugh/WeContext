import hashlib
from http.client import HTTPConnection
import itertools
import json
from pathlib import Path
import subprocess
import tomllib
from urllib.parse import urlsplit


clients = ["WorkBuddy", "Codex", "Doubao", "DoubaoWork"]
tools = {"search_conversations", "get_conversation_context", "get_recent_activity", "search_artifacts"}
root = Path.cwd() / "fixtures"
sequence = itertools.count(1)


def snapshot():
    return {path: (path.stat().st_ino, path.stat().st_mtime_ns, hashlib.sha256(path.read_bytes()).digest())
            for name in ("alpha", "beta", "gamma") for path in (root / name).rglob("*") if path.is_file()}


def run(process):
    def control(command=None):
        if command:
            print(command, file=process.stdin, flush=True)
        return json.loads(process.stdout.readline())

    endpoint = control()["endpoint"]
    before = snapshot()
    assert before and sum(path.suffix == ".sqlite" for path in before) == 3

    def grant(index):
        values = control(f"grant {index}")
        if index == 0:
            config = json.loads(values[0])["mcpServers"]["wecontext"]
            merged = json.loads('{"mcpServers":{"existing":{"command":"fixture"},' + values[1] + '}}')
            assert merged["mcpServers"] == {"existing": {"command": "fixture"}, "wecontext": config}
            config = merged["mcpServers"]["wecontext"]
            assert config["type"] == "streamableHttp"
            address, headers = config["url"], config["headers"]
        elif index == 1:
            config = tomllib.loads(values[0])["mcp_servers"]["wecontext"]
            address, headers = config["url"], config["http_headers"]
        else:
            address, key, value = values
            headers = {key: value}
        assert address == endpoint and set(headers) == {"Authorization"}
        assert headers["Authorization"].startswith("Bearer ")
        return headers

    configs = []
    home = Path.cwd() / "home"
    for index, (name, original) in enumerate([
        (".workbuddy/mcp.json", '{"mcpServers":{"existing":{"command":"fixture"}}}'),
        (".codex/config.toml", '# keep\nmodel = "fixture"\n[projects."/Users/fixture/My Project.v1"] # keep this\ntrust_level = "trusted"\n[projects."/Users/fixture/中文 项目.v2"]\ntrust_level = "trusted"\n[mcp_servers.existing]\ncommand = "fixture"\n'),
    ]):
        file = home / name
        file.parent.mkdir(mode=0o700)
        file.write_text(original)
        assert control(f"install {index}") == [str(file)]
        assert file.stat().st_mode & 0o777 == 0o600
        text = file.read_text()
        if index:
            assert text.startswith(original)
            parsed = tomllib.loads(text)
            assert parsed["projects"]["/Users/fixture/My Project.v1"]["trust_level"] == "trusted"
            assert parsed["projects"]["/Users/fixture/中文 项目.v2"]["trust_level"] == "trusted"
            servers = parsed["mcp_servers"].copy()
            del parsed["mcp_servers"]["wecontext"]
            assert parsed == tomllib.loads(original)
            print("PASS quoted projects, original comments and existing service via tomllib")
        else:
            servers = json.loads(text)["mcpServers"]
        assert servers["existing"] == {"command": "fixture"}
        assert servers["wecontext"]["url"] == endpoint
        configs.append(servers["wecontext"]["http_headers" if index else "headers"])
    configs.extend(grant(i) for i in (2, 3))
    assert len({headers["Authorization"] for headers in configs}) == 4
    credentials = [headers["Authorization"][7:].encode() for headers in configs]

    def rpc(headers, method, params, status=200):
        address = urlsplit(endpoint)
        assert address.scheme == "http" and address.hostname == "127.0.0.1" and address.path == "/mcp"
        payload = dict(jsonrpc="2.0", method=method, params=params)
        if status != 202:
            payload["id"] = next(sequence)
        http = HTTPConnection(address.hostname, address.port, timeout=10)
        try:
            http.request("POST", address.path, json.dumps(payload).encode(),
                         {**headers, "Content-Type": "application/json", "MCP-Protocol-Version": "2025-11-25",
                          "Accept": "application/json, text/event-stream"})
            response = http.getresponse()
            body = response.read()
            assert response.status == status, (method, response.status)
            assert not any(secret in body for secret in credentials)
            if status != 200:
                assert not body
                return
            assert response.getheader("Content-Type") == "application/json"
            reply = json.loads(body)
            assert reply["jsonrpc"] == "2.0" and reply["id"] == payload["id"]
            return reply["result"]
        finally:
            http.close()

    def handshake(headers):
        result = rpc(headers, "initialize", dict(protocolVersion="2025-11-25", capabilities={},
                                                clientInfo=dict(name="same", version="1")))
        assert result["serverInfo"]["name"] == "wecontext"
        rpc(headers, "notifications/initialized", {}, 202)
        assert {tool["name"] for tool in rpc(headers, "tools/list", {})["tools"]} == tools

    def call(headers, name, stale=False, **arguments):
        result = rpc(headers, "tools/call", dict(name=name, arguments=arguments))
        data = json.loads(result["content"][0]["text"])
        serialized = json.dumps(data, ensure_ascii=False)
        for forbidden in ["PRIVATE_MARKER", "INTERNAL_PROJECT", "originProjectPath", "embeddedData", "folder_path", "FILE_BYTES",
                          "TOOL_PRIVATE", str(root), "RklMRV9CWVRFUw=="]:
            assert forbidden not in serialized, name
        if stale:
            assert result["isError"] and data["error"]["code"] == "reference_stale"
        else:
            assert not result.get("isError") and data["ok"], name
        return data

    def search(headers, library):
        hits = call(headers, "search_conversations", query="联合检索", limit=10)["results"]
        assert len(hits) == 8
        devices = {hashlib.sha256(f"device-{number}".encode()).hexdigest()[:12]: number for number in [1, 2]}
        refs = {}
        for hit in hits:
            label = f"{library}-{devices[hit['deviceKey']]}-{hit['agent']}"
            assert hit["device"] == "同名 Mac" and hit["snippet"] == "联合检索 " + label
            refs[hit["reference"]] = label
        assert len(refs) == 8
        assert set(refs.values()) == {f"{library}-{number}-{client}" for number in (1, 2) for client in clients}
        return refs

    for index, headers in enumerate(configs):
        handshake(headers)
        assert control("connected") == sorted(clients[:index + 1])
    print("PASS four MemoryField configurations, wecontext initialize, notifications and tools/list")
    for tool, query in [("search_conversations", "联合检索"), ("get_recent_activity", "联合检索"),
                        ("search_artifacts", "预算清单")]:
        bounds = {"from": "2023-11-14T22:15:01.125Z", "to": "2023-11-15T06:15:01.125+08:00"}
        hit, = call(configs[0], tool, query=query, **bounds)["results"]
        assert hit["sentAt"] == bounds["to"]
        anchor, = call(configs[1], "get_conversation_context", reference=hit["reference"], before=0, after=0)["messages"]
        assert anchor["sentAt"] == hit["sentAt"]
        print("PASS", tool, "-> get_conversation_context", hit["sentAt"])
    rows = call(configs[0], "get_recent_activity", project="银河计划", role="user", limit=10)["results"]
    assert len(rows) == 9 and all(r["project"] == "银河计划" and r["role"] == "user" for r in rows)
    revision, = [r for r in rows if r["snippet"] == "改用 V2"]
    context = call(configs[1], "get_conversation_context", reference=revision["reference"], before=3)
    assert context["messages"][context["anchor"] - 1]["text"] == "改用 V2"
    assert "改用 V3" not in str(context) and "alpha-1-WorkBuddy" in str(context)
    print("PASS project-only recent revision and reference, no cross-project contamination")
    refs = search(configs[0], "alpha")
    for reference, label in refs.items():
        context = call(configs[1], "get_conversation_context", reference=reference, after=1)
        messages = context["messages"]
        assert len(messages) == 3 and context["anchor"] == 2
        assert messages[0]["text"].startswith("开始 " + label)
        assert "12/20 确认采用年付方案 示例版 20人/40人 套餐按年计费 99 元/月，客户选了专业版 10000000000 qa@example.org /Users/SyntheticUser/private https://example.org/a/b?x=1 0123456789abcdef0123456789abcdef Token 用量 1200" in messages[0]["text"] and "核对后文" in messages[0]["text"]
        assert "/Users/SyntheticUser/private" in messages[2]["text"] and "价格不变" in messages[2]["text"]
        assert messages[1]["text"] == "联合检索 " + label
        assert messages[1]["anchor"] and messages[1]["reference"] == reference
        assert messages[2]["text"].startswith("结束 " + label)
        assert [(item["turn"], item["messageNumber"]) for item in messages] == [(1, 1), (1, 2), (2, 3)]
    for tool in ("search_conversations", "get_recent_activity"):
        for term in ("年付方案", "专业版", "10000000000", "qa@example.org", "/Users/SyntheticUser/private", "核对后文"):
            rows = call(configs[0], tool, query=term)["results"]
            assert len(rows) >= 8 and all(term in row["snippet"] for row in rows)
    for tool in ("search_conversations", "get_recent_activity", "search_artifacts"):
        assert call(configs[0], tool, query="PRIVATE_MARKER")["results"] == []
    print("PASS HTTP business text, credential exclusion and context fidelity")
    deep = call(configs[0], "search_conversations", query="中文长文核对")["results"]
    legacy = call(configs[2], "get_recent_activity", agent="Codex", role="assistant", limit=10)["results"]
    devices = {hashlib.sha256(f"device-{number}".encode()).hexdigest()[:12]: number for number in (1, 2)}
    assert len(deep) == 2 and {hit["deviceKey"] for hit in deep} == set(devices)
    for hit in deep:
        phrase = f"中文长文核对alpha-{devices[hit['deviceKey']]}-Codex"
        assert phrase in hit["snippet"] and (hit["turn"], hit["messageNumber"]) == (2, 4)
        raw = hit["reference"]
        parts = raw.split(".")
        expected = len("开篇🌙" + "前" * 1600 + "\n[已遮盖]\n")
        assert len(parts) == 5 and int(parts[3]) == expected > 1200
        window = call(configs[1], "get_conversation_context", reference=raw, before=3, after=0)
        assert window["reference"] == raw and window["anchor"] == 4
        assert [(item["turn"], item["messageNumber"]) for item in window["messages"]] == [
            (1, 1), (1, 2), (2, 3), (2, 4)]
        anchor = window["messages"][3]
        assert anchor["anchor"] and anchor["reference"] == raw and len(anchor["text"]) <= 1202
        assert "\n[已遮盖]\n" + phrase + "\n[已遮盖]\n" in anchor["text"]
        assert anchor["truncatedBefore"] and anchor["truncatedAfter"] and anchor["truncated"]
        for offset in ("0", str(expected + 1), "999999"):
            changed = ".".join(parts[:3] + [offset, parts[-1]])
            call(configs[3], "get_conversation_context", stale=True, reference=changed)
        plain, = [item["reference"] for item in legacy
                  if item["deviceKey"] == hit["deviceKey"] and item["messageNumber"] == 4]
        assert len(plain.split(".")) == 4
        initial, = call(configs[3], "get_conversation_context", reference=plain, before=0, after=0)["messages"]
        assert initial["reference"] == plain and initial["text"].startswith("开篇🌙")
        assert initial["truncated"] and phrase not in initial["text"]
    print("PASS merged entry, cross-client long Chinese anchors, redacted scalar offsets, tampering, legacy and turns")
    recent = call(configs[2], "get_recent_activity", limit=1)["results"]
    assert recent[0]["snippet"].startswith("结束 alpha-2-DoubaoWork")
    files = call(configs[3], "search_artifacts", query="预算清单", limit=10)["results"]
    assert len(files) == 8 and {item["name"] for item in files} == {
        "预算清单-" + label + ".txt" for label in refs.values()}
    for item in files:
        result = call(configs[3], "get_conversation_context", reference=item["reference"])
        anchor = result["messages"][result["anchor"] - 1]
        assert anchor["reference"] == item["reference"] and anchor["anchor"]
        assert anchor["attachments"][0]["name"] == item["name"]
        assert item["title"] == "同名会话 [已遮盖]"
    print("PASS 8 distinct same-ID sessions, anchor and neighbors, redaction, latest message and artifact references")

    old = configs[0]
    configs[0] = grant(0)
    credentials.append(configs[0]["Authorization"][7:].encode())
    rpc(old, "tools/list", {}, 401)
    handshake(configs[0])
    control("revoke 1")
    rpc(configs[1], "tools/list", {}, 401)
    assert control("connected") == sorted([clients[0], *clients[2:]])
    assert search(configs[2], "alpha") == refs
    endpoint = control("switch")["endpoint"]
    assert not control("connected")
    handshake(configs[3])
    rpc(configs[1], "tools/list", {}, 401)
    for reference in refs:
        call(configs[3], "get_conversation_context", stale=True, reference=reference)
    for hit in deep:
        call(configs[3], "get_conversation_context", stale=True, reference=hit["reference"])
    assert set(search(configs[3], "beta")).isdisjoint(refs)
    print("PASS rotation, independent revoke, switch, 8 expired references and fresh beta data")
    # The modern positive case: a session filed under this release's own naming, loaded,
    # cached and indexed by the real reader and cache, is served and searchable like any other.
    endpoint = control("modern")["endpoint"]
    assert not control("connected")
    handshake(configs[3])
    modern = call(configs[3], "search_conversations", query="现代派生目录读回", limit=10)["results"]
    assert len(modern) == 1 and modern[0]["snippet"] == "现代派生目录读回" and modern[0]["device"] == "现代 Mac"
    context = call(configs[3], "get_conversation_context", reference=modern[0]["reference"])
    assert context["anchor"] == 2 and context["messages"][context["anchor"] - 1]["text"] == "现代派生目录读回"
    print("PASS modern derived folder loads, caches, indexes and serves through the server")
    after = snapshot()
    assert before.keys() == after.keys()
    shared = {root / name / "local" / "index-visible-102.sqlite-shm" for name in ("alpha", "beta", "gamma")}
    for path in before:
        if before.get(path) != after.get(path):
            print("Changed", path.relative_to(root), "same content", before[path][2] == after[path][2])
            assert path in shared and before[path][0] == after[path][0]
    assert all(secret not in path.read_bytes() for path in root.rglob("*") if path.is_file() for secret in credentials)
    print("PASS unchanged persistent archive, cache, SQLite and WAL,", len(before.keys() - shared), "files, no tokens")


with subprocess.Popen(["./integration", str(root)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as driver:
    run(driver)
    driver.stdin.close()
    assert driver.wait(timeout=5) == 0
