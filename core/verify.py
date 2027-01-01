"""Offline differential tests for sing-box. No real proxies or DNS required."""
import argparse
import contextlib
from concurrent.futures import ThreadPoolExecutor
import http.client
import json
from pathlib import Path
import socket
import socketserver
import subprocess
import threading
import time
import urllib.parse

IP = "127.0.0.1"
URL = "http://127.0.0.1:18080"
DST = b"\x05\x01\x00\x01" + socket.inet_aton(IP) + (18080).to_bytes(2, "big")


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        # In-process SOCKS responder. Never dials any destination.
        self.connection.settimeout(12)
        if self.rfile.read(3) != b"\x05\x01\x00":
            return
        self.wfile.write(b"\x05\x00")
        if self.rfile.read(10) != DST:
            return
        self.wfile.write(b"\x05\x00\x00\x01" + DST[4:])
        line = self.rfile.readline()
        if line == b"echo\n":
            for _ in range(2):
                self.wfile.write(self.server.marker)
                if self.rfile.readline() != b"echo\n":
                    return
            return
        while self.rfile.readline() not in (b"\r\n", b"", b"\n"):
            pass
        if line.startswith(b"HEAD "):
            with self.server.lock:
                delay = self.server.delay
                gate, self.server.gate = self.server.gate, None
                self.server.probes += 1
                self.server.started.set()
            if delay is None:
                return
            time.sleep(delay)
            if gate is not None and not gate.wait(4):
                return
            with contextlib.suppress(OSError):
                self.wfile.write(b"HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
        elif line.startswith(b"GET ") and self.server.delay is not None:
            self.wfile.write(b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 1\r\n\r\n" + self.server.marker)


class Node(socketserver.ThreadingTCPServer):
    daemon_threads = True

    def __init__(self, name, delay):
        super().__init__((IP, 0), Handler)
        self.name, self.marker, self.probes = name, name.encode(), 0
        self.lock = threading.Lock()
        self.started = threading.Event()
        self.gate = None
        self.delay = delay
        threading.Thread(target=self.serve_forever, args=(.03,), daemon=True).start()

    def set(self, delay, gate=None):
        with self.lock:
            self.delay, self.gate = delay, gate
            self.started.clear()

    def __exit__(self, *args):
        self.shutdown()
        super().__exit__(*args)


def get(port, path):
    with contextlib.closing(http.client.HTTPConnection(IP, port, timeout=6)) as conn:
        conn.request("GET", path)
        response = conn.getresponse()
        return response.status, response.read()


def group(tag, members, tolerance, interval):
    return dict(tag=tag, type="urltest", outbounds=members, url=URL+"/probe",
                tolerance=tolerance, interval=interval, idle_timeout="30m",
                interrupt_exist_connections=False)


def test(core, fixed, timer):
    label = "fixed" if fixed else "control"
    print("version", subprocess.check_output([core, "version"], text=True).splitlines()[0], label, flush=True)
    with contextlib.ExitStack() as stack:
        nodes = [stack.enter_context(Node(n, d)) for n, d in zip("ABCDE", [.075, .26, .11, .14, .18])]
        a, b, c, d, e = nodes
        with contextlib.ExitStack() as sockets:
            ss = [sockets.enter_context(socket.socket()) for _ in range(3)]
            for s in ss:
                s.bind((IP, 0))
            api, port, wide = [s.getsockname()[1] for s in ss]
        cfg = {
            "log": {"level": "error"},
            "inbounds": [dict(type="mixed", tag=k, listen=IP, listen_port=p)
                         for k, p in [("local", port), ("other", wide)]],
            "outbounds": [
                dict(type="selector", tag="Service", default="Region", outbounds=["Region", "Wide"]),
                group("Region", ["A", "B"], 10, "60s"),
                group("Wide", ["A", "B"], 1, "30s"),
                group("Stable", ["A", "B"], 120, "60s"),
                group("Separate", ["C", "D"], 10, "90s"),
                dict(type="selector", tag="Manual", default="A", outbounds=["A", "B"]),
            ] + [dict(type="socks", tag=n.name, server=IP, server_port=n.server_address[1]) for n in nodes],
            "route": {"rules": [{"inbound": ["other"], "action": "route", "outbound": "Wide"}], "final": "Service"},
            "experimental": {"clash_api": {"external_controller": IP+":"+str(api)}},
        }
        def state():
            code, payload = get(api, "/proxies")
            assert code == 200
            p = json.loads(payload)["proxies"]
            assert p["Service"]["now"] == "Region" and p["Manual"]["now"] == "A"
            return [p[k]["now"] for k in ("Region", "Wide", "Stable", "Separate")] + [
                (p[k]["history"] or [{}])[-1].get("delay", 0) for k in "AB"]

        def probe(k):
            code, data = get(api, "/group/"+k+"/delay?timeout=5000")
            assert code == 200, (k, code, data)
            return json.loads(data)

        def business(p=port):
            code, data = get(p, URL+"/request")
            return data.decode() if code == 200 else str(code)

        def leaf(n):
            # Use HTTP on this isolated loopback mock only. Match dashboard timeout.
            params = urllib.parse.urlencode({"url": "HTTP://127.0.0.1:18080/probe", "timeout": 2000})
            code, data = get(api, "/proxies/"+n+"/delay?"+params)
            return code, json.loads(data).get("delay", 0)

        def persistent():
            s = stack.enter_context(socket.create_connection((IP, port), 4))
            stream = stack.enter_context(s.makefile("rb"))
            s.sendall(b"\x05\x01\x00")
            assert stream.read(2) == b"\x05\x00"
            s.sendall(DST + b"echo\n")
            head = stream.read(4)
            assert head[:2] == b"\x05\x00", head
            stream.read({1: 4, 4: 16}[head[3]] + 2)
            assert stream.read(1) == b"A"
            return s, stream

        def report(name):
            s = state()
            print(name, "Region Wide Stable Separate A_ms B_ms", s, "new GET", business(), flush=True)
            return s

        proc = subprocess.Popen([core, "run", "-c", "/dev/stdin"], stdin=subprocess.PIPE,
                                stderr=subprocess.PIPE, stdout=subprocess.DEVNULL, cwd=Path(core).parent)
        try:
            proc.stdin.write(json.dumps(cfg).encode())
            proc.stdin.close()
            for _ in range(1125):
                if proc.poll() is not None:
                    raise RuntimeError(proc.stderr.read()[:350])
                time.sleep(.08)
                try:
                    if min(a.probes, b.probes) >= 3 and all(state()[4:]):
                        break
                except (ConnectionRefusedError, KeyError):
                    pass
            else:
                raise TimeoutError("startup probes did not complete")
            time.sleep(.55)
            # Cold process startup can dominate the simulated RTT. Only establish
            # a baseline here, never retry or discard a test observation below.
            for _ in range(3):
                s = state()
                if s[:3] == ["A", "A", "A"] and 0 < s[4] < 200 and 200 < s[5] < 600:
                    break
                print("warm-up only", s, flush=True)
                for tag in ("Stable", "Wide", "Region"):
                    probe(tag)
            s = state()
            assert s[:3] == ["A", "A", "A"] and 0 < s[4] < 200 and 200 < s[5] < 600, s
            assert business() == "A"
            initial_separate = state()[3]
            if timer:
                # Only Wide is armed on the 30-second timer. Wait for each actual probe.
                assert business(wide) == "A"
                start = time.monotonic()
                release = threading.Event()
                a.set(1.038, release)
                b.set(.278)
                e.set(2.3)
                assert a.started.wait(36) and b.started.wait(2), state()
                print("timer after", round(time.monotonic()-start, 3), flush=True)
                a.set(.08)
                b.set(.52)
                with ThreadPoolExecutor(max_workers=5) as pool:
                    tasks = [pool.submit(leaf, n) for n in "ABCDE"]
                    try:
                        fresh = [f.result() for f in tasks[:2]]
                        assert all(code == 200 for code, _ in fresh), fresh
                        delays = [delay for _, delay in fresh]
                        assert delays[0] + 10 < delays[1], ("invalid fixture order", delays)
                        before = report("before older batch completes")
                        assert before[4:] == delays and before[:2] == ["A", "A"], before
                        assert business() == "A"
                    finally:
                        release.set()
                    results = [f.result() for f in tasks]
                print("flash", results, flush=True)
                assert results[0][0] == results[1][0] == 200 and results[-1][0] == 504
                s = report("overlap")
                if fixed:
                    assert s[:2] == ["A", "A"] and s[4] == results[0][1] and s[5] == results[1][1], s
                else:
                    assert s[:2] == ["A", "B"] and s[4] >= 1000 and s[5] < 500, s
                assert business() == "A"
            else:
                conn, stream = persistent()
                a.set(1.038)
                b.set(.278)
                counts = [n.probes for n in nodes]
                for i in range(3):
                    assert set(probe("Wide")) == {"A", "B"}
                    s = report("shared-"+str(i+1))
                    want = "B" if fixed else "A"
                    assert s[0] == business() == want and s[1] == "B" and s[3] == initial_separate, s
                assert [n.probes-v for n,v in zip(nodes, counts)] == [3,3,0,0,0]
                conn.sendall(b"echo\n")
                assert stream.read(1) == b"A"
                print("old stream A, additional probes 0", flush=True)
                assert probe("Region") and business() == "B"
                a.set(.065)
                b.set(.31)
                probe("Wide")
                s = report("reverse")
                assert s[0] == ("A" if fixed else "B")
                if fixed:
                    a.set(.16)
                    b.set(.09)
                    probe("Wide")
                    assert report("tolerance")[:3] == ["B", "B", "A"]
                    b.set(None)
                    probe("Wide")
                    assert report("failure")[:3] == ["A"] * 3 and business() == "A"
                    a.set(None)
                    probe("Wide")
                    assert state()[4:] == [0,0]
                    b.set(.08)
                    probe("Wide")
                    assert report("recovery")[:3] == ["B"] * 3 and business() == "B"
                    a.set(.55)
                    b.set(.095)
                    with ThreadPoolExecutor(max_workers=2) as pool:
                        older = pool.submit(probe, "Wide")
                        assert a.started.wait(2)
                        a.set(None)
                        probe("Region")
                        older.result()
                    assert state()[4] == 0, state()
                    print("old success cannot resurrect A", flush=True)
                    a.set(.1)
                    b.set(.28)
                    with ThreadPoolExecutor(max_workers=6) as pool:
                        list(pool.map(probe, ["Region", "Wide", "Stable"] * 4))
                    assert state()[0] == business() == "A" and state()[3] == initial_separate, state()
                    print("concurrent probes, manual choice, isolated group PASS", flush=True)
            print("PASS", label, "timer" if timer else "shared", flush=True)
        finally:
            if proc.poll() is None:
                proc.terminate()
            try:
                proc.wait(timeout=4)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
            errors = proc.stderr.read()
            proc.stderr.close()
            assert b"FATAL" not in errors and b"panic:" not in errors, errors[:350]


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("core", type=Path)
    parser.add_argument("--fixed", action="store_true")
    parser.add_argument("--timer", action="store_true")
    args = parser.parse_args()
    test(str(args.core.resolve()), args.fixed, args.timer)
