# webhook — verify webhook signatures for LOOK

Verify inbound webhook signatures with **HMAC-SHA256 in constant time**, built on the
core `crypto::` builtins. A generic verify plus the GitHub and Stripe header formats.
Comparison always uses `crypto::constant_compare`, so an attacker can't discover a valid
signature byte-by-byte via timing.

> **Security:** earlier copies of this module accepted an empty or unset secret, so a request signed with the empty key passed verification.
> It is now an error. If you installed it before, update: `lk module install github.com/codlook/look-modules/webhook`

## Install

```bash
lk module install github.com/codlook/look-modules/webhook
```

```lk
use webhook
```

## Use

```lk
use webhook

route("POST", "/webhooks/stripe", function() {
    $payload = request::body()                       # RAW body — verify before parsing
    $sig = request::header("Stripe-Signature")
    if (!webhook_verify_stripe($payload, $sig, env("STRIPE_WEBHOOK_SECRET"))) {
        return response::error(400, "bad signature")
    }
    $event = json::decode($payload)
    # ... handle the verified event
})
```

**If your application uses `session::` or `cookie::`**, add `csrf::exempt("/webhooks/stripe")`: the sender's
POST carries no CSRF token and would get `403`. Add it only then, because any use of `csrf::` turns
the protection on for the whole application. An exempted route cannot use the session or cookies.
Exempt only a route that verifies the provider's signature before it does anything: on a route
that does not, the exemption simply removes the protection.

## API

| Function | Returns | Description |
|----------|---------|-------------|
| `webhook_sign($payload, $secret)` | `string` | Hex HMAC-SHA256 of the payload (for generating/testing). |
| `webhook_verify($payload, $signature_hex, $secret)` | `bool` | Constant-time compare against a bare hex signature. |
| `webhook_verify_github($payload, $header, $secret)` | `bool` | GitHub's `X-Hub-Signature-256: sha256=<hex>`. |
| `webhook_verify_stripe($payload, $sig_header, $secret)` | `bool` | Stripe's `Stripe-Signature: t=..,v1=..` (signs `t.payload`). |

## Notes

- Every function throws when the secret is empty or not set (an unset environment variable reads as `""`).
- Verify the **raw** request body (`request::body()`) before parsing JSON. Re-serializing
  the body first (even a whitespace change) breaks the signature.
- Stripe's scheme signs `"{t}.{payload}"`; this module reconstructs that and compares
  against every `v1` value (there are two while a secret is being rotated).
- `webhook_verify_stripe` refuses an event signed more than **5 minutes** ago, so a captured
  request cannot be replayed later. The server clock has to be right. Within those 5 minutes
  the same event can still arrive twice: record `$event["id"]` and act on it once.
