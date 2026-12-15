# /// script
# requires-python = ">=3.10"
# dependencies = ["pyyaml"]
# ///
"""Turn the OpenAPI spec's response examples into Insomnia mock routes.

1. Upserts each route into a self-hosted Insomnia mock server (insomnia-mockbin),
   using the same API the Insomnia app uses: PUT /bin/upsert/<mockId><path>.
2. Writes insomnia/orders-mock.yaml, an Insomnia mock-server export you can import
   into the app to see (and edit) the same routes.

POST routes echo the request body back with Liquid templates, so the mock behaves
like a real create endpoint (e.g. {{ req.body.item }}).

Usage: uv run scripts/seed-mock.py [--spec spec/orders-api.yaml] [--mock-url http://localhost:8900]

The Insomnia app gives an imported mock server a new id. To make the mock work from
inside the app too, seed that id as well (find it in the mock server's URL in the app):
  uv run scripts/seed-mock.py --mock-id mock_<id-from-the-app> --no-export
"""
import argparse, json, os, re, sys, urllib.request
import yaml

MOCK_ID = "mock_0d3e5a1c0ffee0000000000000000001"   # must match ^mock_[a-f0-9]{32}$
REASONS = {200: "OK", 201: "Created", 202: "Accepted", 204: "No Content"}


def concrete_path(path, op):
    """/orders/{orderId} -> /orders/ORD-1001 using each path param's example."""
    for p in op.get("parameters", []):
        if p.get("in") == "path":
            ex = p.get("example") or p.get("schema", {}).get("example")
            if ex is None:
                sys.exit(f"path param '{p['name']}' on {path} needs an example to be mocked")
            path = path.replace("{" + p["name"] + "}", str(ex))
    return path


def templated_body(example, op):
    """For writes, echo request-body fields back via Liquid instead of a fixed value."""
    req_schema = (op.get("requestBody", {}).get("content", {})
                  .get("application/json", {}).get("schema", {}))
    if "$ref" in req_schema:
        req_schema = SPEC["components"]["schemas"][req_schema["$ref"].split("/")[-1]]
    echo = set(req_schema.get("properties", {})) & set(example)
    text = json.dumps(example, indent=2)
    for field in echo:
        val = example[field]
        old = f'"{field}": {json.dumps(val)}'
        new = f'"{field}": "{{{{ req.body.{field} }}}}"' if isinstance(val, str) \
            else f'"{field}": {{{{ req.body.{field} | default: 0 }}}}'
        text = text.replace(old, new)
    return text


def build_routes(spec):
    routes = []
    for path, item in spec["paths"].items():
        for method, op in item.items():
            if method not in ("get", "post", "put", "patch", "delete"):
                continue
            code, resp = next((c, r) for c, r in op["responses"].items() if str(c).startswith("2"))
            media = resp.get("content", {}).get("application/json", {})
            example = media.get("example")
            body = "" if example is None else (
                templated_body(example, op) if method in ("post", "put", "patch")
                else json.dumps(example, indent=2))
            routes.append({
                "name": concrete_path(path, op),
                "method": method.upper(),
                "statusCode": int(code),
                "statusText": REASONS.get(int(code), "OK"),
                "mimeType": "application/json",
                "headers": [{"name": "Content-Type", "value": "application/json"},
                            {"name": "X-Mocked-By", "value": "insomnia-mock"}],
                "body": body,
                "operationId": op.get("operationId"),
            })
    return routes


def upsert(mock_url, route):
    har = {
        "status": route["statusCode"], "statusText": route["statusText"],
        "httpVersion": "HTTP/1.1", "headers": route["headers"], "cookies": [],
        "content": {"size": 0, "mimeType": route["mimeType"], "text": route["body"], "compression": 0},
        "headersSize": -1, "bodySize": -1, "redirectURL": "",
    }
    req = urllib.request.Request(
        f"{mock_url}/bin/upsert/{MOCK_ID}{route['name']}", method="PUT",
        data=json.dumps(har).encode(),
        headers={"Content-Type": "application/json", "insomnia-mock-method": route["method"]})
    with urllib.request.urlopen(req, timeout=10) as r:
        out = r.read().decode()
    if "error" in out:            # mockbin returns 200 even on validation errors
        sys.exit(f"mock server rejected {route['method']} {route['name']}: {out}")


def write_export(routes, mock_url, path):
    doc = {
        "type": "mock.insomnia.rest/5.0", "schema_version": "5.1",
        "name": "Orders API Mock",
        "meta": {"id": "wrk_ordersmock000000000000000000001"},
        "server": {"meta": {"id": MOCK_ID}, "url": mock_url, "useInsomniaCloud": False},
        "routes": [{
            "name": r["name"], "meta": {"id": f"mock-route_orders{i:019d}"},
            "method": r["method"], "statusCode": r["statusCode"], "statusText": r["statusText"],
            "mimeType": r["mimeType"], "headers": r["headers"], "body": r["body"],
        } for i, r in enumerate(routes, 1)],
    }
    # The Insomnia app only recognises a v5 file if it starts with "type: ", so no header comment.
    with open(path, "w") as f:
        yaml.safe_dump(doc, f, sort_keys=False, width=200)


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--spec", default="spec/orders-api.yaml")
    ap.add_argument("--mock-url", default=os.environ.get("MOCK_URL", "http://localhost:8900"))
    ap.add_argument("--export", default="insomnia/orders-mock.yaml")
    ap.add_argument("--mock-id", default=MOCK_ID, help="mock server id to seed (default: the pipeline's)")
    ap.add_argument("--no-export", action="store_true", help="don't rewrite the mock export file")
    a = ap.parse_args()
    if not re.fullmatch(r"mock_[a-f0-9]{32}", a.mock_id):
        sys.exit("--mock-id must look like mock_<32 lowercase hex chars>")
    MOCK_ID = a.mock_id
    SPEC = yaml.safe_load(open(a.spec))
    routes = build_routes(SPEC)
    for r in routes:
        upsert(a.mock_url, r)
        print(f"  mocked {r['method']:<6} {r['name']:<20} -> {r['statusCode']}  ({r['operationId']})")
    if not a.no_export:
        write_export(routes, a.mock_url, a.export)
    print(f"\nMock base URL: {a.mock_url}/bin/{MOCK_ID}")
