#!/usr/bin/env bash
# Break the spec on purpose, to show the pipeline catching it.
#
#   scripts/scenario.sh no-example   # governance: getOrder loses its response example -> LINT fails
#   scripts/scenario.sh breaking     # provider renames quantity -> qty. Lint passes, the mock
#                                    # serves the new shape, CONTRACT tests fail before any deploy
#   scripts/scenario.sh reset        # put the good spec back
set -euo pipefail
cd "$(dirname "$0")/.."
SPEC=spec/orders-api.yaml GOOD=spec/.orders-api.good.yaml
[ -f "$GOOD" ] || cp "$SPEC" "$GOOD"
cp "$GOOD" "$SPEC"

case "${1:-}" in
  no-example)
    python3 - "$SPEC" <<'PY'
import sys; p=sys.argv[1]; s=open(p).read()
s=s.replace('''                $ref: "#/components/schemas/Order"
              example:
                id: ORD-1001
                item: espresso-beans
                quantity: 2
                status: shipped
''','''                $ref: "#/components/schemas/Order"
''')
open(p,'w').write(s)
PY
    echo "Removed the example from GET /orders/{orderId}. Run: scripts/pipeline.sh lint" ;;
  breaking)
    sed -i.bak 's/quantity/qty/g' "$SPEC" && rm -f "$SPEC.bak"
    echo "Renamed quantity -> qty everywhere in the spec. Run: scripts/pipeline.sh lint mock contract" ;;
  reset)
    rm -f "$GOOD"; echo "Spec restored."; exit 0 ;;
  *) echo "usage: $0 no-example|breaking|reset" >&2; exit 2 ;;
esac
diff -u "$GOOD" "$SPEC" | tail -n +3 || true
