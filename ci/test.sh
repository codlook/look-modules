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

echo "-- empty secret --"
# An unset secret reads as "": every signing and verifying function must stop, not accept it.
mkdir -p "$T/keys" && cp "$ROOT/jwt/jwt.lk" "$ROOT/webhook/webhook.lk" "$T/keys/"
cat > "$T/keys/t.lk" <<'LK'
use crypto
use json
use "jwt.lk"
use "webhook.lk"
function must_throw($name, $f) {
    try { $f(); print("OPEN " . $name) } catch ($e) {
        if (string::contains("" . $e, "secret is empty or not set")) { print("stop " . $name) } else { print("OTHER " . $name . " " . $e) }
    }
}
use string
$empty = env("LK_TEST_UNSET_SECRET")
must_throw("jwt_sign", function() use ($empty) { jwt_sign(["id" => 1], $empty, null) })
must_throw("jwt_verify", function() use ($empty) { jwt_verify("a.b.c", $empty) })
must_throw("jwt_verify_null", function() { jwt_verify("a.b.c", null) })
must_throw("webhook_sign", function() use ($empty) { webhook_sign("x", $empty) })
must_throw("webhook_verify", function() use ($empty) { webhook_verify("x", crypto::hmac_sha256("x", ""), $empty) })
must_throw("webhook_verify_github", function() use ($empty) { webhook_verify_github("x", "sha256=" . crypto::hmac_sha256("x", ""), $empty) })
must_throw("webhook_verify_stripe", function() use ($empty) { webhook_verify_stripe("x", "t=1,v1=" . crypto::hmac_sha256("1.x", ""), $empty) })
$t = jwt_sign(["id" => 7], "test-key", null)
print("jwt " . (jwt_verify($t, "test-key")["id"]) . " " . (jwt_verify($t, "other") == null))
print("webhook " . webhook_verify("x", webhook_sign("x", "test-key"), "test-key") . " " . webhook_verify("x", webhook_sign("x", "other"), "test-key"))
LK
(cd "$T/keys" && timeout 30 "$LK" t.lk) > "$T/out" 2>&1
for n in jwt_sign jwt_verify jwt_verify_null webhook_sign webhook_verify webhook_verify_github webhook_verify_stripe; do
    grep -qx "stop $n" "$T/out" && ok "$n refuses an empty secret" || { bad "$n with an empty secret"; grep -E " $n( |$)|rror" "$T/out" | head -3 | sed 's/^/      /'; }
done
grep -qxE 'jwt 7 (true|1)' "$T/out" && ok "jwt: a real secret still signs and verifies" || { bad "jwt with a real secret"; grep -E '^jwt|rror' "$T/out" | head -3; }
grep -qxE 'webhook (true|1) (false|0)?' "$T/out" && ok "webhook: a real secret still verifies, a wrong one does not" || { bad "webhook with a real secret"; grep -E '^webhook|rror' "$T/out" | head -3; }

echo "-- stripe signature --"
mkdir -p "$T/stripe" && cp "$ROOT/webhook/webhook.lk" "$T/stripe/"
cat > "$T/stripe/t.lk" <<'LK'
use crypto
use date
use "webhook.lk"
function head($t, $key) { return "t=" . $t . ",v1=" . crypto::hmac_sha256($t . ".body", $key) }
$now = date::timestamp()
function say($n, $v) { if ($v) { print("yes " . $n) } else { print("no " . $n) } }
say("fresh", webhook_verify_stripe("body", head($now, "k"), "k"))
say("age240", webhook_verify_stripe("body", head($now - 240, "k"), "k"))
say("age400", webhook_verify_stripe("body", head($now - 400, "k"), "k"))
say("second_v1", webhook_verify_stripe("body", head($now, "old") . ",v1=" . crypto::hmac_sha256($now . ".body", "k"), "k"))
say("wrong_key", webhook_verify_stripe("body", head($now, "other"), "k"))
say("bad_time", webhook_verify_stripe("body", head("12abc", "k"), "k"))
say("no_header", webhook_verify_stripe("body", null, "k"))
LK
(cd "$T/stripe" && timeout 30 "$LK" t.lk) > "$T/out" 2>&1
for want in "yes fresh" "yes age240" "no age400" "yes second_v1" "no wrong_key" "no bad_time" "no no_header"; do
    grep -qx "$want" "$T/out" && ok "stripe signature: $want" || { bad "stripe signature: wanted '$want'"; grep -E "${want#* }|rror" "$T/out" | head -3 | sed 's/^/      /'; }
done

[ $fail = 0 ] && echo "PASS" || echo "FAIL"
exit $fail
