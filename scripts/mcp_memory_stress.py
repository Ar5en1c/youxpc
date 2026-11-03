#!/usr/bin/env python3
"""Call read-only youxpc tools many times over MCP stdio and log the server's memory.

    python3 scripts/mcp_memory_stress.py .build/debug/youxpc pc_snapshot,pc_screenshot 600 --app TextEdit

Starts its own `youxpc mcp`, calls each listed tool `calls` times in turn and
prints the process's phys_footprint (from `footprint -p`) every `--every` calls.
Only read-only tools are used, so nothing is clicked or typed. A failed
pc_screenshot stops the run, because on failure the server brings the app to
the front. Receipts and the virtual cursor are switched off for the run.
Written for the Nov 3 2026 leak; see docs/memory-leak-2026-11-03.md.
"""
import argparse, json, os, re, subprocess, sys, time

TOOL_ARGS = {
    "pc_snapshot": lambda app: {"app": app, "full": True},
    "pc_read": lambda app: {"app": app},
    "pc_state": lambda app: {},
    "pc_screenshot": lambda app: {"app": app},
    "pc_wait": lambda app: {"condition": "elementExists", "value": "youxpc-no-such-element-xyz", "app": app, "timeout": 0.3, "interval": 0.1},
}


def footprint_mb(pid):
    out = subprocess.run(["footprint", "-p", str(pid)], capture_output=True, text=True).stdout
    m = re.search(r"Footprint:\s+([\d.]+)\s+(KB|MB|GB)", out)
    if not m:
        m = re.search(r"phys_footprint:\s+([\d.]+)\s+(KB|MB|GB)", out)
    if not m:
        return None
    v, unit = float(m.group(1)), m.group(2)
    return v / 1024 if unit == "KB" else v * 1024 if unit == "GB" else v


class Client:
    def __init__(self, binary, env):
        self.p = subprocess.Popen([binary, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, env=env)
        self.next_id = 1

    def send(self, method, params=None, notify=False):
        msg = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            msg["params"] = params
        if not notify:
            msg["id"] = self.next_id
            self.next_id += 1
        self.p.stdin.write((json.dumps(msg) + "\n").encode())
        self.p.stdin.flush()
        if notify:
            return None
        line = self.p.stdout.readline()
        if not line:
            raise RuntimeError("server closed stdout")
        return json.loads(line)

    def close(self):
        try:
            self.p.stdin.close()
            self.p.wait(timeout=10)
        except Exception:
            self.p.kill()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("binary")
    ap.add_argument("tools", help="comma-separated tools, run one after another in one process")
    ap.add_argument("calls", type=int)
    ap.add_argument("--app", default="TextEdit")
    ap.add_argument("--every", type=int, default=50)
    ap.add_argument("--out", default=None)
    a = ap.parse_args()

    env = dict(os.environ)
    env["YOUXPC_RECEIPTS"] = "off"   # keep the user's receipts log untouched
    env["YOUXPC_CURSOR"] = "off"
    env["YOUXPC_TOOLS"] = "full"
    c = Client(a.binary, env)
    c.send("initialize", {"protocolVersion": "2024-11-05", "capabilities": {},
                          "clientInfo": {"name": "leak-stress", "version": "0"}})
    c.send("notifications/initialized", notify=True)
    rows = []
    pid = c.p.pid
    base = footprint_mb(pid)
    print(f"pid={pid} start footprint={base:.1f} MB", flush=True)
    rows.append(("start", 0, base))
    for tool in a.tools.split(","):
        t0 = time.time()
        errors = 0
        sample = None
        for i in range(1, a.calls + 1):
            r = c.send("tools/call", {"name": tool, "arguments": TOOL_ARGS[tool](a.app)})
            res = r.get("result", {})
            if res.get("isError") or "error" in r:
                errors += 1
                if sample is None:
                    sample = json.dumps(r)[:400]
                if tool == "pc_screenshot":
                    # A failed capture makes the server activate the app. Stop at once.
                    print(f"screenshot failed, aborting: {sample}", flush=True)
                    c.close()
                    sys.exit(2)
            if i % a.every == 0:
                fp = footprint_mb(pid)
                rows.append((tool, i, fp))
                print(f"{tool:14s} {i:5d} calls  footprint {fp:8.1f} MB  ({time.time()-t0:.0f}s, errors {errors})", flush=True)
        if sample:
            print(f"  first error: {sample}", flush=True)
    c.close()
    if a.out:
        with open(a.out, "w") as f:
            f.write("tool,calls,footprint_mb\n")
            for t, n, fp in rows:
                f.write(f"{t},{n},{fp:.1f}\n")


if __name__ == "__main__":
    main()
