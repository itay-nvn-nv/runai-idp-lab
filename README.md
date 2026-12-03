# runai-idp-lab

Turnkey identity provider for Run:AI, built on [authentik](https://goauthentik.io). Deploys an isolated IDP on a Kubernetes cluster, seeded with ready-to-use users and groups, and attaches it to a Run:AI control plane as an OIDC or SAML identity provider.

It can run indefinitely on its own; attaching a control plane is a separate, optional step. Users and groups come from [`realm.json`](realm.json); the providers and claim mappings are built against authentik's API.

> Lab and demo tooling. Every seeded user has the password `123456`.

## What you get

1. **`deploy.sh`** — Helm release `authentik` (server + worker + PostgreSQL, fronted by an Ingress, a Gateway API HTTPRoute, or a LoadBalancer), a bootstrap admin with an API token, and the users and groups seeded with **placeholder** control-plane URLs.
2. **`integrate.sh`** *(optional)* — given a Run:AI control plane URL, reconcile the providers, create the IDP connector, and create the projects and group access rules listed in `realm.json`.
3. **`cleanup.sh`** — remove the integration only, or the whole install.

Both an OIDC and a SAML provider are created, sitting side by side over the same user base. Only one is attached to Run:AI at a time; `RUNAI_IDP_TYPE` picks which.

Placeholder URLs are required at deploy time because the real control plane URL and the IDP alias are not known yet. The seed uses:

```
https://runai-ctrl-plane.placeholder.invalid/auth/realms/runai/broker/RUNAI_IDP_ALIAS_PLACEHOLDER/endpoint
```

Integrate replaces the host with the real URL, then `03-runai-setup.sh` fills in the alias the control plane generates.

## Prerequisites

- `kubectl` pointed at the **authentik** cluster
- `helm` 3
- `jq`
- `openssl` (only for the self-signed TLS option)
- An Ingress controller, a Gateway API gateway, **or** a cloud LoadBalancer (detected automatically; see [Exposure](#exposure))
- A StorageClass for PostgreSQL (persistence is disabled if none exists)
- Outbound access from that cluster to the Run:AI control plane **only when you run integrate**
- The Run:AI control plane must be able to reach the authentik public URL (OIDC discovery / SAML metadata)
- A Run:AI cluster already connected to that control plane, since integrate reads the department and cluster id from it
- Run:AI self-hosted 2.26 or 3.0 — the scripts adapt to either, see [2.26 vs 3.0](#226-vs-30)

## 1) Deploy authentik

```bash
./deploy.sh
```

You will be asked for a hostname (for example `authentik.example.com`). DNS or `/etc/hosts` must resolve it to the Ingress / LoadBalancer.

Non-interactive example:

```bash
AUTHENTIK_HOSTNAME=authentik.example.com \
AUTHENTIK_TLS_SECRET=my-tls \
INGRESS_CLASS=nginx \
./deploy.sh
```

Useful environment variables:

| Variable | Meaning |
|--|--|
| `AUTHENTIK_HOSTNAME` | Public hostname (required in non-interactive mode) |
| `AUTHENTIK_NAMESPACE` | Namespace (default `authentik`) |
| `AUTHENTIK_ADMIN_EMAIL` | Bootstrap admin email (default `admin@acme.zzz`) |
| `AUTHENTIK_ADMIN_PASSWORD` | Bootstrap admin password (default: generated) |
| `AUTHENTIK_BOOTSTRAP_TOKEN` | API token used by the scripts (default: generated) |
| `AUTHENTIK_TLS_SECRET` | Existing `kubernetes.io/tls` secret |
| `AUTHENTIK_TLS_SECRET_NAMESPACE` | Copy that secret from another namespace |
| `AUTHENTIK_TLS_MODE` | `existing`, `selfsigned`, or `none` |
| `AUTHENTIK_SKIP_TLS` | Set to skip TLS (HTTP) |
| `EXPOSE_MODE` | `ingress`, `gateway`, or `loadbalancer` (default: detected) |
| `INGRESS_CLASS` | IngressClass name (default: detected) |
| `GATEWAY_NAME` | Gateway to attach the HTTPRoute to (default: detected when unambiguous) |
| `GATEWAY_NAMESPACE` | Namespace of that gateway |
| `AUTHENTIK_URL_PATH` | Serve authentik under a path prefix instead of at the root |
| `AUTHENTIK_STORAGE_CLASS` | PostgreSQL PVC class |
| `AUTHENTIK_USE_EMPTYDIR` | Disable the PostgreSQL PVC |
| `AUTHENTIK_CHART_REPO` | Chart repo (default `https://charts.goauthentik.io`) |
| `AUTHENTIK_CHART_VERSION` | Chart version (default `2026.8.6`) |
| `AUTHENTIK_HELM_RELEASE` | Helm release name (default `authentik`) |
| `OIDC_CLIENT_ID` | OAuth2 client id (default `lab-oidc-client`) |
| `RUNAI_SCOPE_NAME` | Scope carrying the Run:AI claims (default `runai`) |
| `AUTHENTIK_FORCE` | Skip confirmation prompts where applicable |

The admin password and API token are generated on first deploy and **reused** on subsequent runs, because PostgreSQL keeps the password it was initialised with and changing `secret_key` invalidates sessions. Read them back with:

```bash
kubectl -n authentik get secret authentik-admin \
  -o jsonpath='{.data.AUTHENTIK_BOOTSTRAP_PASSWORD}' | base64 -d
```

TLS:

- Prefer a real certificate the remote Run:AI control plane will trust.
- Self-signed is generated locally with `openssl` and stored as a TLS secret. Unlike the Bitnami Keycloak chart, the authentik chart has no self-signed helper. OIDC/SAML from Run:AI will fail until that certificate is trusted on the control plane.
- LoadBalancer mode is HTTP only (no Ingress terminator).

When it finishes, authentik is up with users, groups, mappings, and both providers, and **no** Run:AI connection. Admin console: `https://<hostname>/if/admin/` (`akadmin` / generated password).

## Exposure

How traffic reaches authentik is worked out from the cluster, so `EXPOSE_MODE` is usually unnecessary:

| What the cluster has | What you get |
|--|--|
| An IngressClass and no gateway | `ingress` — the chart's Ingress |
| A Gateway API gateway and no IngressClass | `gateway` — an HTTPRoute attached to that gateway |
| Both | You are asked; non-interactive runs take `ingress` |
| Neither | `loadbalancer` (HTTP only) |

Setting `EXPOSE_MODE` explicitly always wins. The detection treats "a gateway and no IngressClass at all" as the gateway signal because a cluster can keep IngressClass-less leftover Ingress objects from a controller that no longer exists, and those would otherwise look like a working ingress.

In gateway mode the gateway is found automatically when the cluster has exactly one; otherwise set `GATEWAY_NAME` and `GATEWAY_NAMESPACE`. The gateway terminates TLS with its own certificate, so no TLS secret is created. Deploy warns if no listener sets `allowedRoutes` to accept routes from other namespaces, since the HTTPRoute lives in the authentik namespace and would be rejected.

### Sharing a hostname with the control plane

If the only publicly trusted certificate belongs to the control-plane hostname, authentik can live under a path on it instead of getting its own subdomain:

```bash
AUTHENTIK_HOSTNAME=runai.example.com \
AUTHENTIK_URL_PATH=/authentik \
./deploy.sh
```

That sets `AUTHENTIK_WEB__PATH`, so authentik expects the prefix on **every** request including in-cluster health checks, and the HTTPRoute matches the prefix ahead of the control plane's catch-all `/` route. The instance base URL stays scheme-and-host only — authentik appends the path itself and rejects a base URL that carries one.

## 2) Optional: integrate a remote Run:AI control plane

### 2.26 vs 3.0

Deploying authentik is version-agnostic — `deploy.sh` never calls Run:AI. The differences below are confined to `integrate.sh` and `cleanup.sh`, which do, and the scripts absorb them on their own: nothing has to be configured per version.

| | 2.26 and earlier | 3.0 |
|--|--|--|
| Roles list | `GET /api/v1/authorization/roles` | `GET /api/v2/authorization/roles` — **v1 answers 404** |
| Deprecated roles | matched by name only | also flagged per role with `deprecated` / `effectiveEnabled` |
| `AI practitioner` id | 21 | 20 |
| `Department administrator` id | 24 | 23 |
| `Department viewer` id | 17 | 16 |
| `System administrator` id | 11 | 11 |
| `token`, `idps`, `org-unit/*`, `access-rules` | v1 | v1, unchanged |

Only the roles list moved. `03-runai-setup.sh` asks v2 first and falls back to v1, and resolves every role id by name, so one seed covers both releases — see [Role resolution](#role-resolution).

The 3.0 column is verified against control plane 3.0.21 and the [v3.0 REST API reference](https://docs.nvidia.com/run-ai/self-hosted/reference/rest-api/endpoints/authentication-and-authorization/roles); the 2.26 column is what this repo was originally built and tested against. NVIDIA publishes machine-readable docs for 3.0 only, so a 2.26 tenant is the authority for its own column.

### Running it

Run this against the **same kube context** as deploy (so the script can read the API token). Integration runs **on this machine** by default, because it must reach both the authentik URL and the Run:AI control plane. Kind / env-in-a-click clusters often cannot open TCP to a different Run:AI ELB.

```bash
./integrate.sh
```

Non-interactive:

```bash
RUNAI_CTRL_PLANE_URL=https://runai.example.com \
RUNAI_IDP_TYPE=OIDC \
./integrate.sh
```

Control-plane login defaults to `test@run.ai` / `Abcd!234` (override with `RUNAI_ADMIN_USERNAME` / `RUNAI_ADMIN_PASSWORD`). `RUNAI_IDP_TYPE` is `OIDC` or `SAML`.

Run:AI serves one IDP at a time. Switching protocol means removing the current one first, otherwise integrate stops rather than wiring the provider to the other protocol's broker alias:

```bash
./cleanup.sh --integration-only
RUNAI_IDP_TYPE=SAML ./integrate.sh
```

To run the in-cluster Job instead (only if that cluster can egress to the control plane):

```bash
INTEGRATE_MODE=in-cluster ./integrate.sh
```

The job:

1. Checks authentik and Run:AI are reachable
2. Re-runs `02-authentik-setup.sh`, which is create-or-reconcile: existing objects get their redirect URI / ACS URL / audience rewritten to the real control plane URL
3. Reuses `03-runai-setup.sh` to create the IDP, rewrite the provider redirect URI with the generated alias, and create the projects and access rules from the `runai` section of `realm.json`

## Seeded users and groups

From [`realm.json`](realm.json). Edit that file before deploying, or manage users in the admin UI afterwards.

The directory models a small AI research company — 20 people in eight teams — rather than a set of permission tiers. Groups come on two axes, which is how a real directory is usually laid out:

- **Org groups** (`attributes.kind: team`) say who you work with. The GID is the team's POSIX group, and every member carries it as their primary `GID`, so teammates share ownership of the project directory a workload mounts.
- **Entitlement groups** (`attributes.kind: entitlement`) say what you may do in Run:AI. They cut across teams and are what the tenant- and department-scoped access rules bind to.

Every user belongs to one org group and (except the service account) one entitlement group, so `GROUPS` and `SUPPLEMENTARYGROUPS` carry more than one value and the mapping is actually exercised.

### Users

Sign in with the email below; every password is `123456`.

The last column is what each person can do in Run:AI, which follows entirely from their groups: the org group carries `AI practitioner` on that team's project, and the entitlement group carries the tenant- or department-scoped role. `runai-researchers` has no rule of its own, so for its members the org group is the whole story. Which project each team maps to, and the scope of each role, is in [Projects and access rules](#projects-and-access-rules).

| Email | Name | Title | Org group | Entitlement group | UID | GID | Run:AI role |
|--|--|--|--|--|--|--|--|
| `maya.rosen@acme.zzz` | Maya Rosen | Head of Research | `research-llm` | `runai-department-admins` | 3101 | 6100 | AI practitioner + Department administrator |
| `daniel.okafor@acme.zzz` | Daniel Okafor | Principal Research Scientist | `research-llm` | `runai-researchers` | 3102 | 6100 | AI practitioner |
| `wei.chen@acme.zzz` | Wei Chen | Research Scientist | `research-llm` | `runai-researchers` | 3103 | 6100 | AI practitioner |
| `priya.nair@acme.zzz` | Priya Nair | PhD Research Intern | `research-llm` | `runai-researchers` | 3104 | 6100 | AI practitioner |
| `tomas.varga@acme.zzz` | Tomas Varga | Computer Vision Team Lead | `research-vision` | `runai-researchers` | 3201 | 6200 | AI practitioner |
| `aisha.rahman@acme.zzz` | Aisha Rahman | Research Scientist | `research-vision` | `runai-researchers` | 3202 | 6200 | AI practitioner |
| `lucas.moreau@acme.zzz` | Lucas Moreau | Research Engineer | `research-vision` | `runai-researchers` | 3203 | 6200 | AI practitioner |
| `ivan.petrov@acme.zzz` | Ivan Petrov | ML Platform Engineering Lead | `ml-platform` | `runai-admins` | 3301 | 6300 | AI practitioner + System administrator |
| `sara.lindqvist@acme.zzz` | Sara Lindqvist | MLOps Engineer | `ml-platform` | `runai-researchers` | 3302 | 6300 | AI practitioner |
| `omar.haddad@acme.zzz` | Omar Haddad | Site Reliability Engineer | `ml-platform` | `runai-admins` | 3303 | 6300 | AI practitioner + System administrator |
| `nina.kovac@acme.zzz` | Nina Kovac | Data Engineering Lead | `data-engineering` | `runai-researchers` | 3401 | 6400 | AI practitioner |
| `kofi.mensah@acme.zzz` | Kofi Mensah | Data Engineer | `data-engineering` | `runai-researchers` | 3402 | 6400 | AI practitioner |
| `hannah.weiss@acme.zzz` | Hannah Weiss | Data Annotation Specialist | `data-engineering` | `runai-viewers` | 3403 | 6400 | AI practitioner + Department viewer |
| `gregory.patel@acme.zzz` | Gregory Patel | IT Systems Administrator | `it-infrastructure` | `runai-admins` | 3501 | 6500 | System administrator |
| `elena.costa@acme.zzz` | Elena Costa | Identity and Access Administrator | `it-infrastructure` | `runai-admins` | 3502 | 6500 | System administrator |
| `rachel.adler@acme.zzz` | Rachel Adler | Finance Business Partner | `finance-ops` | `runai-viewers` | 3601 | 6600 | Department viewer |
| `marco.rossi@acme.zzz` | Marco Rossi | Research Program Manager | `finance-ops` | `runai-viewers` | 3602 | 6600 | Department viewer |
| `yuki.tanaka@acme.zzz` | Yuki Tanaka | Visiting Researcher (university partner) | `external-collaborators` | `runai-researchers` | 3701 | 6700 | AI practitioner |
| `pedro.alvarez@acme.zzz` | Pedro Alvarez | Partner Research Intern — **deactivated** | `external-collaborators` | `runai-viewers` | 3702 | 6700 | AI practitioner + Department viewer |
| `svc-training-pipeline@acme.zzz` | Training Pipeline Service Account | Automation account for scheduled training jobs | `service-accounts` | — | 3900 | 6900 | AI practitioner |

`it-infrastructure` and `finance-ops` have no project of their own, so their members hold only the role their entitlement group grants. The two groups whose project is not named after them are `service-accounts`, which works inside `ml-platform`, and `external-collaborators`, which works inside `external-collab`.

`pedro.alvarez` is seeded with `"enabled": false` so the lab includes an offboarded account whose contract ended: the user, groups and password all exist, but sign-in is refused until someone reactivates it. Flip the flag in `realm.json`, or the toggle in Directory → Users, to see the difference at the login screen.

UIDs are allocated per division (31xx language model research, 32xx vision, 33xx platform, 34xx data, 35xx IT, 36xx finance, 37xx external, 39xx automation), which is how sites with POSIX home directories usually hand them out.

These are regular users, not authentik administrators; they can sign in to Run:AI but cannot reach the authentik admin interface.

### Groups

| Group | GID | Kind | Purpose |
|--|--|--|--|
| `research-llm` | 6100 | team | Language model research team |
| `research-vision` | 6200 | team | Computer vision research team |
| `ml-platform` | 6300 | team | ML platform and infrastructure engineering |
| `data-engineering` | 6400 | team | Dataset pipelines, curation and annotation |
| `it-infrastructure` | 6500 | team | Corporate IT and identity administration |
| `finance-ops` | 6600 | team | Finance and research program management |
| `external-collaborators` | 6700 | team | University partners and contractors, time-boxed access |
| `service-accounts` | 6900 | team | Non-human accounts used by automation |
| `runai-admins` | 7001 | entitlement | System administrator at tenant scope |
| `runai-department-admins` | 7002 | entitlement | Department administrator over the research department |
| `runai-researchers` | 7010 | entitlement | Submits workloads; shared POSIX group for the datasets mount |
| `runai-viewers` | 7020 | entitlement | Read-only access to workloads, quota and cost reporting |

### Projects and access rules

`integrate.sh` reads the `runai` section of `realm.json` and creates one project per team, then binds groups to roles:

| Group | Run:AI role | Scope | Role id on 2.26 | Role id on 3.0 |
|--|--|--|--|--|
| `research-llm` | AI practitioner | project `research-llm` (8 GPU deserved) | 21 | 20 |
| `research-vision` | AI practitioner | project `research-vision` (4 GPU) | 21 | 20 |
| `ml-platform` | AI practitioner | project `ml-platform` (2 GPU) | 21 | 20 |
| `service-accounts` | AI practitioner | project `ml-platform` | 21 | 20 |
| `data-engineering` | AI practitioner | project `data-engineering` (1 GPU) | 21 | 20 |
| `external-collaborators` | AI practitioner | project `external-collab` (1 GPU) | 21 | 20 |
| `runai-admins` | System administrator | tenant | 11 | 11 |
| `runai-department-admins` | Department administrator | department | 24 | 23 |
| `runai-viewers` | Department viewer | department | 17 | 16 |

A Run:AI access rule is a (subject, role, scope) triple, so a project-scoped role has to be bound to the group that defines the project's membership — which is why the team groups, not `runai-researchers`, carry the practitioner rules. `runai-researchers` has no rule of its own on purpose: it exists as the entitlement marker IT manages, and its GID rides along in `SUPPLEMENTARYGROUPS` as the shared group for a datasets mount. That asymmetry is deliberate; not every directory group has to map to an access rule.

`Department viewer` rather than `Viewer` for the read-only group: the two differ only in that `Viewer` adds node, node pool and network topology visibility, which finance and program management have no reason to see.

#### Role resolution

Role ids are database identities the control plane hands out while seeding its predefined roles, not constants, so `03-runai-setup.sh` resolves them by name on every run. The two id columns above are what a 2.26 and a 3.0 tenant happen to produce, and three of the four moved between those releases; do not rely on either. Each rule may list several candidate names so a rename between releases does not break the seed.

Which endpoint serves that list is itself version-dependent — see [2.26 vs 3.0](#226-vs-30). The script tries v2, falls back to v1, and prints which one answered.

On 3.0 every list endpoint pages at 50 entries by default and rejects a `limit` above 500, so the reads that have to see the whole collection ask for 500. The same parameter goes to 2.26, where it has not been measured.

None of that is taken on trust. A read that answers non-2xx yields nothing and names the status, and so does a 2xx whose body is not JSON — which is how a control plane answers a path it does not serve: 200 and the web console's HTML rather than a 404. Handing that page to `jq` is what once made the moved roles endpoint look like an empty role list instead of a version mismatch, so a refused `limit`, a path that moves again, or a tenant that genuinely has no roles now each report themselves.

**No legacy roles are used.** The control plane still serves its deprecated roles — `Research manager`, `L1 researcher`, `L2 researcher`, `ML engineer`, `Environment administrator`, `Credentials administrator`, `Data source administrator`, `Compute resource administrator`, `Template administrator`, `Data volume administrator`, and whichever role it has renamed to `… (Legacy)` — and they answer the roles API like any other, so a seed could bind one by accident. `role_id_for` filters them out, which means asking for a deprecated role resolves to nothing and the rule is skipped rather than silently applied.

How they are recognised differs by release, and both ways are applied at once:

- **2.26** sends nothing to distinguish them, so the names above are the only signal — hence the hardcoded list, taken from that control plane's own `static-legacy-roles`.
- **3.0** marks each one with `deprecated: true` and exposes `effectiveEnabled`, so a role deprecated after this was written is still caught. A 3.0.21 tenant flags exactly the ten names above, and adds an eleventh, `Department administrator (Legacy)`, which the `… (Legacy)` pattern already covered.

A rule whose role or scope cannot be resolved is skipped with a warning, and the script fails outright if that happened to every rule — an IDP with no authorised users is worth stopping for. The tenant id, which no endpoint returns on its own, is read back from the control plane's own tenant-scoped admin rule.

To change the shape of the organisation, edit `realm.json` and re-run. New users and groups are created on the next seed; existing ones are left alone so edits made in the admin UI survive.

## CLI v1 Support (Optional)

env-in-a-click self-hosted clusters come pre-packaged with OIDC flags in the kube-apiserver deployment:

```
    - --oidc-client-id=runai
    - --oidc-issuer-url=https://my-runai-ctrl-plane.com/auth/realms/runai
    - --oidc-username-prefix=-
```

But if you want to use CLI v1 with the SSO users, you need to add OIDC group flags as well:

```
    - --oidc-groups-claim=groups
    - --oidc-username-claim=email
```

**CLI v2 works regardless, as it authenticates with ctrl plane.**

## Coming from the old Keycloak setup

This repo previously shipped two Keycloak paths: one that deployed its own Keycloak, and one that configured a realm inside the Keycloak bundled with Run:AI. Both are gone. If you are used to the Keycloak admin console, the concepts map like this:

| Keycloak | authentik | Where in the UI |
|--|--|--|
| Realm `mock-idp` | *(no equivalent)* — one flat instance | — |
| Client | Application + Provider (split in two) | Applications → Applications / Providers |
| Protocol mapper | Property Mapping | Customisation → Property Mappings |
| User attributes `UID` / `GID` | Attributes (YAML on the user) | Directory → Users → Attributes |
| Group attribute `GID` | Attributes on the group | Directory → Groups |
| Authentication flows | Flows & Stages | Flows & Stages |
| Admin REST API | `/api/v3` | System → API Browser |

Objects are created with plain API calls rather than a blueprint, so everything stays editable in the admin UI and nothing re-applies over manual changes. Re-running `deploy.sh` or `integrate.sh` only touches the control-plane URLs; it will not revert users, groups, or mappings you edited by hand.

### Claims

All Run:AI claims come from a single scope mapping named **Run:AI Claims** bound to the `runai` scope:

| Claim | Source |
|--|--|
| `UID` | `user.attributes.UID` |
| `GID` | `user.attributes.GID` |
| `GROUPS` | names of the user's groups |
| `SUPPLEMENTARYGROUPS` | `GID` attribute of each of the user's groups |
| `email` | `user.email` |

Because the mapping lives on a custom scope, `integrate.sh` asks the control plane for `openid profile email runai`. If you rename the scope, set `RUNAI_SCOPE_NAME` so both sides agree.

`SUPPLEMENTARYGROUPS` is populated here. The old Keycloak realm told Run:AI to read that claim but never emitted it; delete the line from the mapping expression in the UI if you want the previous behaviour back.

## Cleanup

Remove Run:AI objects only (authentik stays):

```bash
./cleanup.sh --integration-only
```

That deletes every IDP registered on the control plane, every project named in `realm.json`, and every access rule held by a seeded group, then resets the stored control-plane URL to the placeholder. Provider redirect URIs are left pointing at the old alias; the next integrate rewrites them.

Cleanup reads those three lists with the same checks the seed uses, so a control plane it cannot reach, or an endpoint a later release has moved, is reported and the run ends by saying the teardown is incomplete. Without that, an unreadable list and an empty one look identical, and cleanup would claim success while leaving objects behind.

Destroy the Helm release and namespace (and Run:AI objects if integrated):

```bash
./cleanup.sh
```

In gateway mode the HTTPRoute is deleted before the namespace, so the gateway stops advertising the hostname immediately instead of answering for a backend that is shutting down. Nothing is created outside the namespace apart from that route, so there is nothing else to collect.

Type `yes` to confirm, or set `AUTHENTIK_FORCE=1`.

## Differences worth knowing

- **No realms.** Users, groups, and providers are global to the instance. For a single IDP with a single user base this costs nothing; for several isolated mock IDPs, deploy more than one release.
- **The admin is an instance superuser.** There is no realm-scoped admin, so `akadmin` has full control. The password is generated rather than `admin`/`admin` for that reason.
- **Two deployments, not one.** A worker pod runs alongside the server; it owns background tasks. Recent authentik versions no longer need Redis, so the datastore is PostgreSQL alone.
- **An external IDP is always deployed.** Unlike the old bundled-Keycloak path, there is no zero-deployment option: authentik, its database, and a route into the cluster are required. A control-plane cluster that cannot expose a hostname cannot host this.
- **Run:AI's docs assume Keycloak.** Anything you escalate to Run:AI support about SSO will be answered in Keycloak terms.

## Layout

```
deploy.sh             # helm upgrade --install + seed job
integrate.sh          # attach a Run:AI control plane
cleanup.sh
lib.sh
realm.json            # seeded users and groups
manifests/            # seed / integrate Jobs, HTTPRoute
scripts/              # health checks, API seeding, Run:AI setup
```
