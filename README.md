# Insomnia in CI/CD: `inso` quality gates + the Insomnia mock server

**Story:** the checkout team needs the Orders API **before the backend exists**. The API spec is the
contract. Its examples become an **Insomnia mock server**, and the checkout team's expectations are an
**Insomnia collection with tests**. `inso` runs those tests in the pipeline: first against the mock, then
through Kong Gateway. Bad specs and breaking changes are stopped in the pull request, before anything ships.

```
 spec/orders-api.yaml ──► 1 LINT ──► 2 MOCK ──────────► 3 CONTRACT ──► 4 BUILD ──────────► 5 GATEWAY
 (OpenAPI = contract)    inso lint   examples become    inso run       deck openapi2kong   ephemeral Kong,
                         spec +      Insomnia mock      collection     (plugins from       upstream = mock,
                         .spectral   routes (self-      -e mock        x-kong-plugin-*)    SAME tests:
                                     hosted mockbin)                                       inso -e gateway
                                                                               main only ─► deploy to Konnect
```

| Stage | Tool | Fails the build when |
|---|---|---|
| 1. Lint | `inso lint spec` + `spec/.spectral.yaml` | the spec breaks a governance rule (no operationId, no tags, no contact, **2xx response without an example**) |
| 2. Mock | self-hosted Insomnia mock (`insomnia-mockbin` + Redis), routes seeded from spec examples | the mock server rejects a route |
| 3. Contract | `inso run collection -e mock` | the API no longer gives the consumer what it needs |
| 4. Build | `deck file openapi2kong` + `deck file validate` | the generated gateway config is invalid |
| 5. Gateway | ephemeral Kong (DB-less) + `inso run collection -e gateway` | the API behaves differently through the gateway |
| 6. Deploy | `deck gateway sync` to Konnect (GitHub Actions, `main`), then `scripts/pipeline.sh konnect` runs the same collection through the Konnect-managed data plane | the diff or sync fails, or the live data plane fails the collection |

## Files

| Path | What it is |
|---|---|
| `spec/orders-api.yaml` | OpenAPI 3 spec, with an example on every response and gateway plugins as `x-kong-plugin-*` |
| `spec/.spectral.yaml` | Governance rules. `inso lint spec` picks this up automatically because it sits next to the spec |
| `insomnia/orders-collection.yaml` | Insomnia collection (v5 export): 3 requests, 9 tests, `mock` and `gateway` environments. **Import it into Insomnia** |
| `insomnia/orders-mock.yaml` | Insomnia mock-server export, generated from the spec by `seed-mock.py`. **Import it into Insomnia** to see the routes |
| `mock/docker-compose.yaml` | Self-hosted Insomnia mock (`:8900`), Redis, and the ephemeral Kong (`:8910`, `gateway` profile) |
| `scripts/seed-mock.py` | Turns the spec's response examples into mock routes, using the same API the Insomnia app uses |
| `scripts/pipeline.sh` | The pipeline. GitHub Actions calls the same stages |
| `scripts/scenario.sh` | Breaks the spec on purpose, so you can show each gate failing |
| `.github/workflows/api-pipeline.yaml` | GitHub Actions: lint → mock + contract + gateway → deploy (main) |

**Needs:** `inso` 12.x, `deck`, `uv`, Docker. The mock image is amd64 only, so it runs emulated on
Apple Silicon (slow first start, fine after that). About 600 MB of Docker memory with Kong running.

---

## Demo script (~15 min)

### 0. Before the call
```bash
cd insomnia-cicd
scripts/scenario.sh reset
scripts/pipeline.sh            # warm up: pulls images, all green
```
In the Insomnia app: **Import** `insomnia/orders-collection.yaml` and `insomnia/orders-mock.yaml`.
The app gives the imported mock server a **new id** (shown in the mock server's URL in the app). The
pipeline only seeds its own id, so seed the app's id too, or the mock looks empty from inside the app:
```bash
uv run scripts/seed-mock.py --mock-id mock_<id-from-the-app> --no-export
```
Redis has no volume, so after `scripts/pipeline.sh down` run `scripts/pipeline.sh mock` and this again.

### 1. Tell: the problem (1 min)
"The checkout team is blocked on the Orders team. When the backend does land, a renamed field breaks
checkout in production. We want both teams working off one contract, with the pipeline enforcing it."

### 2. Show: design to mock, in Insomnia (4 min)
1. Open `spec/orders-api.yaml`. Point at the **examples**: they're the mock data. Point at
   `x-kong-plugin-*`: gateway policy lives with the spec.
2. In Insomnia, open **Orders API Mock**. The routes came straight from the spec examples.
3. Open the **Orders API - Consumer Contract** collection, `mock` environment, and **Send** *Create order*.
   The mock echoes `moka-pot` / `3` back: the response is templated (`{{ req.body.item }}`), not static.
4. Show the **Tests** tab (after-response scripts). These are the checkout team's expectations.
   Use the **Collection Runner** to run all of them: 9/9 green, and no backend exists.

### 3. Show: the same thing headless with `inso` (3 min)
```bash
scripts/pipeline.sh lint mock contract
```
"Same collection, same tests, no UI. This is what runs in CI." Open
`.github/workflows/api-pipeline.yaml`: every step is one `inso`, `deck` or `pipeline.sh` line.

### 4. Show: the gates catching problems (5 min)
**Governance:** someone adds an endpoint without an example (so it can't be mocked):
```bash
scripts/scenario.sh no-example
scripts/pipeline.sh lint          # ❌ success-response-needs-example ... exit 1
```
**Breaking change:** the Orders team renames `quantity` to `qty`. The spec is still valid, so lint passes:
```bash
scripts/scenario.sh breaking
scripts/pipeline.sh lint mock contract   # lint ✅, mock serves the new shape, contract ❌ 3 failed
```
"The mock already serves the new shape, and the checkout team's contract fails. In a PR, this is a red
check before a line of backend code was written or anything was deployed."
```bash
scripts/scenario.sh reset
```

### 5. Show: through the gateway (2 min)
```bash
scripts/pipeline.sh build gateway
```
decK builds Kong config from the spec. A throwaway Kong starts with **the mock as its upstream**, and
the **same collection** runs again through it. Note `X-Correlation-ID` and `RateLimit-*` on the
response: those plugins came from the spec. On `main`, the `deploy` job syncs the same file to Konnect
and runs the same collection as a smoke test.

### 6. Tell: recap (1 min)
- One spec gives you the mock, the gateway config, and the docs.
- One Insomnia collection is the design-time test, the CI gate, and the post-deploy smoke test.
- `inso` is the bridge from the desktop app to the pipeline: `lint spec`, `run collection`, `run test`.

```bash
scripts/pipeline.sh down       # teardown
```

---

## Wiring up GitHub Actions

The `lint` and `test` jobs need no secrets: the mock and Kong run as containers on the runner.

The `deploy` job (push to `main` or a manual run) syncs `build/kong.yaml` to the Konnect control plane
**`insomnia-cicd-demo`** with `deck gateway diff` + `deck gateway sync --select-tag orders-api-cicd`.
A data plane on the presenter's laptop is connected to that control plane, so the config CI deploys
goes live there. The smoke test then runs locally, because GitHub can't reach a laptop:

```bash
scripts/pipeline.sh mock konnect   # mock up, local DP pulls config from Konnect, same 9 tests through it
```

| Kind | Name | Value |
|---|---|---|
| Variable | `KONNECT_CONTROL_PLANE_NAME` | `insomnia-cicd-demo` |
| Variable | `KONNECT_ADDR` | `https://us.api.konghq.com` |
| Variable | `ORDERS_UPSTREAM_URL` | `http://mockbin:8080/bin/mock_0d3e5a1c0ffee0000000000000000001` (the mock, as the local DP sees it) |
| Secret | `KONNECT_TOKEN` | Konnect PAT or system-account token: `gh secret set KONNECT_TOKEN` |
| Variable (optional) | `GATEWAY_URL` | only for a gateway GitHub can reach; turns on the in-CI smoke test |
| Secret (optional) | `ORDERS_API_TOKEN` | bearer token, if that gateway enforces auth |

**Local data plane setup** (not in git): `certs/tls.crt` + `certs/tls.key` (pinned to the control plane)
and `certs/konnect.env` with `KONNECT_CP_HOST` / `KONNECT_TP_HOST` from the control plane's overview page.

## Gotchas found while building this
- The **Insomnia app** only recognises a v5 export if the file starts with `type: `. A leading `#` comment makes the import fail with "No importers found for file". `inso` does not check this.
- `inso lint spec` uses the `.spectral*` file **next to the spec file**. Lint the plain OpenAPI file:
  linting an Insomnia export file "passes" with only an unrecognized-format warning.
- In inso 12.4, override a built-in Spectral rule with the short form (`operation-tags: error`).
  The object form (`severity: error`) crashes with a bare `FATAL`.
- Importing a mock-server export into the app **does not push routes** to a self-hosted mock. Routes
  are pushed when you edit or send one in the app, or by `seed-mock.py` (`PUT /bin/upsert/...`).
- An unknown path on the mock returns **200 with an empty body**, not 404. Assert on the body, not just the status.
- `inso run collection --ci` needs `-e <env>` when there is more than one sub-environment, and
  `insomnia.environment.get()` only sees the active sub-environment, not the base one.
- `kong/kong-gateway:3.16` without a license runs **READ ONLY** (every request gets 426). The ephemeral gateway
  uses 3.12 (free mode). Set `KONG_IMAGE` and `KONG_LICENSE_DATA` to use a newer image.
