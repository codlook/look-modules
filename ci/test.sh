#!/usr/bin/env bash
# Every module compiles, and ai_stream joins SSE lines that arrive split across network chunks
# (a local server stands in for the API; no key or network needed).
# Usage: ci/test.sh <lk> <lk-fcgi>
set -u
LK=$(realpath "$1"); ROOT=$(cd "$(dirname "$0")/.." && pwd)
fail=0; ok() { echo "  ok   $1"; }; bad() { echo "  FAIL $1"; fail=1; }
T=$(mktemp -d); SRV=; trap '[ -n "$SRV" ] && kill $SRV 2>/dev/null; rm -rf "$T"' EXIT

echo "-- compile --"
for f in "$ROOT"/*/*.lk; do
    n=${f#"$ROOT/"}
    if (cd "$(dirname "$f")" && "$LK" --check "$(basename "$f")") > "$T/out" 2>&1; then ok "$n"
    else bad "$n"; head -3 "$T/out" | sed 's/^/      /'; fi
done

echo "-- ai_stream --"
# Each SSE event is cut in the middle and sent as separate chunks with a pause in between.
cat > "$T/sse.py" <<'PY'
import http.server, json, sys, time
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        self.send_response(200); self.send_header("Content-Type", "text/event-stream")
        self.send_header("Transfer-Encoding", "chunked"); self.end_headers()
        body = "".join("event: content_block_delta\ndata: " + json.dumps({"type": "content_block_delta", "delta": {"type": "text_delta", "text": t}}) + "\n\n"
                       for t in ["Hello", ", ", "split ", "world"]) + "data: [DONE]\n\n"
        for i in range(0, len(body), 23):
            part = body[i:i + 23].encode()
            self.wfile.write(b"%x\r\n%s\r\n" % (len(part), part)); self.wfile.flush(); time.sleep(0.02)
        self.wfile.write(b"0\r\n\r\n")
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
python3 "$T/sse.py" 18093 2>/dev/null & SRV=$!
for _ in $(seq 1 50); do (echo > /dev/tcp/127.0.0.1/18093) 2>/dev/null && break; sleep 0.1; done
mkdir -p "$T/app/lib" && cp "$ROOT/ai/ai.lk" "$T/app/lib/"
cat > "$T/app/t.lk" <<'LK'
use "lib/ai.lk";
$r = ai_stream([["role" => "user", "content" => "hi"]], function($t) { print("TOKEN[" . $t . "]"); },
               ["api_key" => "test", "endpoint" => "http://127.0.0.1:18093/v1/messages"]);
print(json::encode($r));
LK
# The stand-in server is on 127.0.0.1, which LOOK's SSRF protection blocks unless allowed.
(cd "$T/app" && LOOK_ALLOW_SSRF=1 timeout 30 "$LK" t.lk) > "$T/out" 2>&1
got=$(grep -o 'TOKEN\[[^]]*\]' "$T/out" | tr -d '\n')
want='TOKEN[Hello]TOKEN[, ]TOKEN[split ]TOKEN[world]'
[ "$got" = "$want" ] && ok "every token arrives once, in order, though lines were split across chunks" \
                     || { bad "tokens: got '$got', want '$want'"; tail -5 "$T/out" | sed 's/^/      /'; }

[ $fail = 0 ] && echo "PASS" || echo "FAIL"
exit $fail
