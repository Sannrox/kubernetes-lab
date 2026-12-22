#!/usr/bin/env python3
"""Streaming chat-completions load test for an OpenAI-compatible inference engine (stdlib only).

For each concurrency level it sends a fixed prompt with a fixed max_tokens and measures time to
first token, decode speed per request, aggregate tokens/s, end-to-end latency and errors. Prints a
table and appends it, with a timestamp and the settings, to loadtest/results.txt.

  loadtest.py --target svc/llama-server:8080 --model qwen3:1.7b -c 1 4 16 --label "engine=llama np=4"

--target port-forwards to a Service through kubectl (KUBECONFIG from the environment) on a free
local port; --url talks to an endpoint directly. --max-ttft-p95 makes the exit code a gate (drills).
"""

import argparse
import json
import re
import subprocess
import sys
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from pathlib import Path

# The request number in front defeats the engines' prompt cache, so every request pays its prefill
# like distinct user prompts would; everything else stays fixed.
PROMPT = "Request {n}. Explain step by step how a CPU executes a single machine instruction, in as much detail as you can."
RESULTS = Path(__file__).with_name("results.txt")


def one_request(url: str, model: str, max_tokens: int, n: int) -> dict:
    """Sends one streaming request. Returns ttft, e2e (seconds), tokens, and error (None if fine)."""
    body = json.dumps({
        "model": model,
        "messages": [{"role": "user", "content": PROMPT.format(n=n)}],
        "max_tokens": max_tokens,
        "temperature": 0,
        "stream": True,
        "stream_options": {"include_usage": True},
    }).encode()
    req = urllib.request.Request(f"{url}/v1/chat/completions", body, {"content-type": "application/json"})
    start = time.perf_counter()
    ttft, chunks, usage = None, 0, None
    try:
        with urllib.request.urlopen(req, timeout=600) as resp:
            for raw in resp:
                line = raw.decode().strip()
                if not line.startswith("data: ") or line == "data: [DONE]":
                    continue
                event = json.loads(line[6:])
                usage = event.get("usage") or usage
                for choice in event.get("choices", []):
                    delta = choice.get("delta", {})
                    # Thinking models stream their reasoning in a separate field; it is output too.
                    if delta.get("content") or delta.get("reasoning_content") or delta.get("reasoning"):
                        chunks += 1
                        if ttft is None:
                            ttft = time.perf_counter() - start
    except Exception as exc:  # any failure counts as an error for this request
        return {"error": f"{type(exc).__name__}: {exc}"}
    tokens = (usage or {}).get("completion_tokens") or chunks
    if ttft is None or tokens == 0:
        return {"error": "no tokens"}
    return {"ttft": ttft, "e2e": time.perf_counter() - start, "tokens": tokens, "error": None}


def pct(values: list[float], q: float) -> float:
    """Percentile with linear interpolation (q in 0..100)."""
    s = sorted(values)
    k = (len(s) - 1) * q / 100
    lo = int(k)
    hi = min(lo + 1, len(s) - 1)
    return s[lo] + (s[hi] - s[lo]) * (k - lo)


def run_level(url: str, model: str, max_tokens: int, conc: int, requests: int) -> dict:
    """Runs `requests` requests with `conc` in flight at a time and summarizes them."""
    start = time.perf_counter()
    with ThreadPoolExecutor(conc) as pool:
        results = list(pool.map(lambda n: one_request(url, model, max_tokens, n), range(requests)))
    wall = time.perf_counter() - start
    ok = [r for r in results if r["error"] is None]
    errors = [r["error"] for r in results if r["error"] is not None]
    row = {"conc": conc, "reqs": requests, "errors": len(errors)}
    if ok:
        ttft, e2e = [r["ttft"] for r in ok], [r["e2e"] for r in ok]
        # Decode speed per request: tokens after the first one over the time after the first one.
        per_req = [(r["tokens"] - 1) / (r["e2e"] - r["ttft"]) for r in ok if r["e2e"] > r["ttft"]]
        row |= {
            "ttft_p50": pct(ttft, 50), "ttft_p95": pct(ttft, 95),
            "tps_req": sum(per_req) / len(per_req) if per_req else 0.0,
            "tps_agg": sum(r["tokens"] for r in ok) / wall,
            "e2e_p50": pct(e2e, 50), "e2e_p95": pct(e2e, 95),
        }
    if errors:
        print(f"  c={conc}: {len(errors)} errors, first: {errors[0]}", file=sys.stderr)
    return row


def table(rows: list[dict]) -> str:
    """Plain fixed-width table, one line per concurrency level."""
    head = f"{'conc':>4} {'reqs':>4} {'err':>3} {'ttft p50':>9} {'ttft p95':>9} {'tok/s/req':>9} {'tok/s agg':>9} {'e2e p50':>8} {'e2e p95':>8}"
    lines = [head]
    for r in rows:
        if "ttft_p50" in r:
            lines.append(f"{r['conc']:>4} {r['reqs']:>4} {r['errors']:>3} {r['ttft_p50']:>8.2f}s {r['ttft_p95']:>8.2f}s "
                         f"{r['tps_req']:>9.1f} {r['tps_agg']:>9.1f} {r['e2e_p50']:>7.1f}s {r['e2e_p95']:>7.1f}s")
        else:
            lines.append(f"{r['conc']:>4} {r['reqs']:>4} {r['errors']:>3}   (all requests failed)")
    return "\n".join(lines)


def port_forward(target: str) -> tuple[subprocess.Popen, str]:
    """Starts kubectl port-forward to svc/name:port on a free local port; returns process and base URL."""
    svc, port = target.rsplit(":", 1)
    proc = subprocess.Popen(["kubectl", "-n", "lab", "port-forward", svc, f":{port}"],
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    line = proc.stdout.readline()
    m = re.search(r"127\.0\.0\.1:(\d+)", line)
    if not m:
        proc.kill()
        sys.exit(f"port-forward to {target} failed: {line.strip()}")
    return proc, f"http://127.0.0.1:{m.group(1)}"


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    where = ap.add_mutually_exclusive_group(required=True)
    where.add_argument("--target", help="Service to port-forward to, e.g. svc/llama-server:8080")
    where.add_argument("--url", help="base URL of the engine, e.g. http://127.0.0.1:8080")
    ap.add_argument("--model", required=True)
    ap.add_argument("-c", "--concurrency", type=int, nargs="+", default=[1, 4, 16])
    ap.add_argument("--max-tokens", type=int, default=128)
    ap.add_argument("--requests", type=int, default=0, help="per level; default 2 x concurrency, at least 4")
    ap.add_argument("--label", default="", help="settings to record with the results, e.g. engine=llama np=4")
    ap.add_argument("--max-ttft-p95", type=float, help="exit 1 if any level's TTFT p95 is above this (seconds)")
    ap.add_argument("--no-save", action="store_true", help="do not append to results.txt")
    args = ap.parse_args()

    proc, url = port_forward(args.target) if args.target else (None, args.url.rstrip("/"))
    try:
        warm = one_request(url, args.model, 8, -1)  # loads the model if the engine loads lazily; not measured
        if warm["error"]:
            print(f"warm-up request failed: {warm['error']}", file=sys.stderr)
        rows = [run_level(url, args.model, args.max_tokens, c, args.requests or max(4, 2 * c))
                for c in args.concurrency]
    finally:
        if proc:
            proc.kill()

    out = table(rows)
    print(out)
    if not args.no_save:
        stamp = datetime.now().isoformat(timespec="seconds")
        with RESULTS.open("a") as f:
            f.write(f"\n# {stamp} {args.label} model={args.model} max_tokens={args.max_tokens}\n{out}\n")
    failed = any(r["errors"] for r in rows)
    if args.max_ttft_p95 is not None:
        failed |= any(r.get("ttft_p95", float("inf")) > args.max_ttft_p95 for r in rows)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
