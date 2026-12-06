# runai-idp-lab

Turnkey SSO for a self-hosted Run:AI. Deploys [authentik](https://goauthentik.io) as an identity provider, seeds it with a realistic directory of users and groups, and attaches it to your control plane as OIDC — along with the Run:AI projects and access rules those groups imply.

> Lab and demo tooling. Every seeded user has the password `123456`.

## Quick start

Point `kubectl` at the cluster running your Run:AI control plane, then:

```bash
./deploy.sh
./integrate.sh
```

No arguments and no prompts. Both scripts read what they need from the cluster: the control-plane hostname off the Ingress in `runai-backend`, authentik's own hostname as `authentik.` in front of it, the TLS certificate already serving that domain, the ingress class, and the storage class. Each prints what it chose and the variable that overrides it.

You need:

- `kubectl`, `helm` 3 and `jq` on this machine
- Run:AI self-hosted 2.26 or 3.0, with a cluster already connected to it — integrate reads the cluster and department id from the control plane
- Wildcard DNS on the control-plane domain, so `authentik.<domain>` resolves to the same ingress
- This machine able to reach both the control plane and the authentik URL, and the control plane able to reach the authentik URL for OIDC discovery

If authentik has to live on a **different** cluster from the control plane, see [Separate clusters](#separate-clusters).

## What you get

authentik at `https://authentik.<your-domain>/`, admin console at `/if/admin/`. Deploy prints the generated `akadmin` password; read it back any time with:

```bash
kubectl -n authentik get secret authentik-admin \
  -o jsonpath='{.data.AUTHENTIK_BOOTSTRAP_PASSWORD}' | base64 -d
```

On the Run:AI side: an OIDC identity provider, five projects, and nine access rules. The Run:AI login page gains an SSO button; sign in through it as any seeded user.

Four logins worth knowing, every password `123456`:

| Email | Sees |
|--|--|
| `gregory.patel@acme.zzz` | System administrator, tenant-wide |
| `maya.rosen@acme.zzz` | Department administrator, plus her team's project |
| `wei.chen@acme.zzz` | One project, as a practitioner |
| `rachel.adler@acme.zzz` | Read-only across the department |

Both an OIDC and a SAML provider are created over the same user base. Run:AI serves one at a time and OIDC is attached by default; see [SAML instead of OIDC](#saml-instead-of-oidc).

## The seeded directory

From [`realm.json`](realm.json). Edit that file before deploying, or manage users in the admin UI afterwards.

The directory models a small AI research company — 20 people in eight teams — rather than a set of permission tiers. Groups come on two axes, which is how a real directory is usually laid out:

- **Org groups** (`attributes.kind: team`) say who you work with. The GID is the team's POSIX group, and every member carries it as their primary `GID`, so teammates share ownership of the project directory a workload mounts.
- **Entitlement groups** (`attributes.kind: entitlement`) say what you may do in Run:AI. They cut across teams and are what the tenant- and department-scoped access rules bind to.

Every user belongs to one org group and (except the service account) one entitlement group, so `GROUPS` and `SUPPLEMENTARYGROUPS` carry more than one value and the mapping is actually exercised.

### Users

Sign in with the email below. The last column follows entirely from the groups: the org group carries `AI practitioner` on that team's project, and the entitlement group carries the tenant- or department-scoped role.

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

`integrate.sh` reads the `runai` section of `realm.json`, creates one project per team, then binds groups to roles:

| Group | Run:AI role | Scope |
|--|--|--|
| `research-llm` | AI practitioner | project `research-llm` (8 GPU deserved) |
| `research-vision` | AI practitioner | project `research-vision` (4 GPU) |
| `ml-platform` | AI practitioner | project `ml-platform` (2 GPU) |
| `service-accounts` | AI practitioner | project `ml-platform` |
| `data-engineering` | AI practitioner | project `data-engineering` (1 GPU) |
| `external-collaborators` | AI practitioner | project `external-collab` (1 GPU) |
| `runai-admins` | System administrator | tenant |
| `runai-department-admins` | Department administrator | department |
| `runai-viewers` | Department viewer | department |

A Run:AI access rule is a (subject, role, scope) triple, so a project-scoped role has to be bound to the group that defines the project's membership — which is why the team groups, not `runai-researchers`, carry the practitioner rules. `runai-researchers` has no rule of its own on purpose: it exists as the entitlement marker IT manages, and its GID rides along in `SUPPLEMENTARYGROUPS` as the shared group for a datasets mount. Not every directory group has to map to an access rule.

`Department viewer` rather than `Viewer` for the read-only group: the two differ only in that `Viewer` adds node, node pool and network topology visibility, which finance and program management have no reason to see.

Role ids are database identities the control plane hands out while seeding its predefined roles, not constants, and three of the four moved between 2.26 and 3.0. They are resolved by name on every run, with several candidate names per rule so a rename does not break the seed. Deprecated roles are filtered out, so a seed can never bind `L1 researcher` or anything else Run:AI has since retired. A rule whose role or scope cannot be resolved is skipped with a warning, and the run fails outright if that happened to every rule — an IDP with no authorised users is worth stopping for.

## Re-running

Both scripts are create-or-reconcile, so running them again is the normal way to apply a change:

- Edit `realm.json` and re-run to add users, groups, projects or rules. Existing objects are left alone, so anything you changed in the admin UI survives.
- Objects are created with plain API calls rather than a blueprint, so everything stays editable in the UI and nothing re-applies over manual edits.
- A re-run of `deploy.sh` after integrating keeps the live SSO connection: it recognises the broker alias the control plane generated and leaves the redirect URI pointing at it.
- The admin password and API token are generated once and reused, because PostgreSQL keeps the password it was initialised with and changing `secret_key` invalidates sessions.

## Cleanup

Remove the Run:AI objects and leave authentik running:

```bash
./cleanup.sh --integration-only
```

That deletes every IDP registered on the control plane, every project named in `realm.json`, and every access rule held by a seeded group, then resets the stored control-plane URL to a placeholder. If a list cannot be read, the run says the teardown is incomplete rather than reporting success — an unreadable list and an empty one otherwise look identical.

Destroy everything, Helm release and namespace included:

```bash
./cleanup.sh
```

Type `yes` to confirm, or set `AUTHENTIK_FORCE=1`.

---

# Reference

## Environment variables

Everything below is detected or defaulted; set one only to override.

### Deploy

| Variable | Meaning |
|--|--|
| `AUTHENTIK_HOSTNAME` | Public hostname (default: `authentik.` + the control-plane domain) |
| `AUTHENTIK_NAMESPACE` | Namespace (default `authentik`) |
| `AUTHENTIK_ADMIN_EMAIL` | Bootstrap admin email (default `admin@acme.zzz`) |
| `AUTHENTIK_ADMIN_PASSWORD` | Bootstrap admin password (default: generated) |
| `AUTHENTIK_BOOTSTRAP_TOKEN` | API token used by the scripts (default: generated) |
| `AUTHENTIK_TLS_SECRET` | Existing `kubernetes.io/tls` secret (default: a certificate the cluster already serves for the hostname) |
| `AUTHENTIK_TLS_SECRET_NAMESPACE` | Copy that secret from another namespace |
| `AUTHENTIK_TLS_MODE` | `existing`, `selfsigned`, or `none` |
| `AUTHENTIK_SKIP_TLS` | Set to skip TLS (HTTP) |
| `EXPOSE_MODE` | `ingress`, `gateway`, or `loadbalancer` (default: detected) |
| `INGRESS_CLASS` | IngressClass name (default: detected) |
| `GATEWAY_NAME` / `GATEWAY_NAMESPACE` | Gateway to attach the HTTPRoute to (default: detected when unambiguous) |
| `AUTHENTIK_URL_PATH` | Serve authentik under a path prefix instead of at the root |
| `AUTHENTIK_STORAGE_CLASS` | PostgreSQL PVC class |
| `AUTHENTIK_USE_EMPTYDIR` | Disable the PostgreSQL PVC |
| `AUTHENTIK_CHART_REPO` / `AUTHENTIK_CHART_VERSION` | Chart source (default `https://charts.goauthentik.io`, `2026.8.6`) |
| `AUTHENTIK_HELM_RELEASE` | Helm release name (default `authentik`) |
| `OIDC_CLIENT_ID` | OAuth2 client id (default `lab-oidc-client`) |
| `RUNAI_SCOPE_NAME` | Scope carrying the Run:AI claims (default `runai`) |
| `AUTHENTIK_FORCE` | Skip confirmation prompts |

### Integrate

| Variable | Meaning |
|--|--|
| `RUNAI_CTRL_PLANE_URL` | Control plane (default: `https://` + the host on the `runai-backend` Ingress) |
| `RUNAI_BACKEND_NAMESPACE` | Where to look for that Ingress (default `runai-backend`) |
| `RUNAI_IDP_TYPE` | `OIDC` or `SAML` (default `OIDC`) |
| `RUNAI_ADMIN_USERNAME` / `RUNAI_ADMIN_PASSWORD` | Control-plane login (default `test@run.ai` / `Abcd!234`) |
| `INTEGRATE_MODE` | `local` (default) or `in-cluster` |

## Separate clusters

When authentik is not on the control-plane cluster there is nothing to detect, so name both ends:

```bash
AUTHENTIK_HOSTNAME=authentik.example.com AUTHENTIK_TLS_SECRET=my-tls ./deploy.sh
RUNAI_CTRL_PLANE_URL=https://runai.example.com ./integrate.sh
```

Run integrate against the **same kube context** as deploy, so it can read the API token. It runs on your machine by default because it has to reach both ends; `INTEGRATE_MODE=in-cluster` moves it into a Job, which only works if that cluster can egress to the control plane.

Without a certificate that already covers the hostname, deploy falls back to a self-signed one generated with `openssl`. Deploy still succeeds, which makes this the one default that looks healthy and fails later: OIDC discovery from Run:AI will not work until that certificate is trusted on the control plane. Prefer a real certificate, or [share the control plane's hostname](#sharing-a-hostname-with-the-control-plane).

## Exposure

How traffic reaches authentik is worked out from the cluster, so `EXPOSE_MODE` is rarely needed:

| What the cluster has | What you get |
|--|--|
| An IngressClass and no gateway | `ingress` — the chart's Ingress |
| A Gateway API gateway and no IngressClass | `gateway` — an HTTPRoute attached to that gateway |
| Both | You are asked; non-interactive runs take `ingress` |
| Neither | `loadbalancer` (HTTP only) |

"A gateway and no IngressClass at all" is the gateway signal because a cluster can keep IngressClass-less leftover Ingress objects from a controller that no longer exists, and those would otherwise look like a working ingress.

In gateway mode the gateway is found automatically when the cluster has exactly one; otherwise set `GATEWAY_NAME` and `GATEWAY_NAMESPACE`. The gateway terminates TLS with its own certificate, so no TLS secret is created, and deploy warns if no listener accepts routes from other namespaces.

### Sharing a hostname with the control plane

If the only publicly trusted certificate belongs to the control-plane hostname, authentik can live under a path on it instead of getting its own subdomain:

```bash
AUTHENTIK_HOSTNAME=runai.example.com AUTHENTIK_URL_PATH=/authentik ./deploy.sh
```

That sets `AUTHENTIK_WEB__PATH`, so authentik expects the prefix on **every** request including in-cluster health checks, and the route matches the prefix ahead of the control plane's catch-all `/`. The instance base URL stays scheme-and-host only — authentik appends the path itself and rejects a base URL that carries one.

## SAML instead of OIDC

Run:AI serves one IDP at a time, so switching protocol means removing the current one first. Otherwise integrate stops rather than wiring the provider to the other protocol's broker alias:

```bash
./cleanup.sh --integration-only
RUNAI_IDP_TYPE=SAML ./integrate.sh
```

## Claims

All Run:AI claims come from one scope mapping, **Run:AI Claims**, bound to the `runai` scope:

| Claim | Source |
|--|--|
| `UID` | `user.attributes.UID` |
| `GID` | `user.attributes.GID` |
| `GROUPS` | names of the user's groups |
| `SUPPLEMENTARYGROUPS` | `GID` attribute of each of the user's groups |
| `email` | `user.email` |

Because the mapping lives on a custom scope, integrate asks the control plane for `openid profile email runai`. If you rename the scope, set `RUNAI_SCOPE_NAME` so both sides agree.

The `email` scope is served by a second mapping, **Run:AI Email**, in place of authentik's shipped one. The shipped mapping hardcodes `email_verified: false`, Keycloak copies that onto the brokered user, and the oauth2-proxy in front of a workload then rejects the token with `email in id_token isn't verified` — a 500 on the workload URL that the browser renders as a "403 — permissions" page, while the Run:AI UI and CLI keep working. Keycloak's `trustEmail` does not help: it means "trust the IdP's claim", and only forces `true` when the claim is absent.

Keycloak imports brokered users once (`syncMode: IMPORT`), so anyone who logged in before this fix keeps `email_verified = false` no matter what authentik sends afterwards. Flip the flag on those users in the control plane's Keycloak, or delete them there so the next login re-imports them.

## Coming from Keycloak

Run:AI's own docs and support answer SSO questions in Keycloak terms. The concepts map like this:

| Keycloak | authentik | Where in the UI |
|--|--|--|
| Realm | *(no equivalent)* — one flat instance | — |
| Client | Application + Provider (split in two) | Applications → Applications / Providers |
| Protocol mapper | Property Mapping | Customisation → Property Mappings |
| User attributes `UID` / `GID` | Attributes (YAML on the user) | Directory → Users → Attributes |
| Group attribute `GID` | Attributes on the group | Directory → Groups |
| Authentication flows | Flows & Stages | Flows & Stages |
| Admin REST API | `/api/v3` | System → API Browser |

Two other differences worth knowing: there are no realms, so users, groups and providers are global to the instance and several isolated IDPs mean several releases; and `akadmin` is an instance superuser with no realm-scoped equivalent, which is why its password is generated rather than `admin`/`admin`.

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
