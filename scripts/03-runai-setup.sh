#!/bin/sh
set -e

echo "======================================"
echo "RUN:AI SETUP (authentik)"
echo "======================================"

# Registers authentik with the control plane: create the IDP connector, resolve
# the alias Run:AI generates for it, rewrite the provider to match, then create
# the projects and access rules described by the .runai section of the seed.

SHARED="${SHARED_DIR:-/shared-files}"
SEED="${SEED_FILE:-/authentik-seed/realm.json}"
OBJECTS="$SHARED/authentik_objects.json"
RESP=/tmp/ak_resp.json

AK_API="${AK_HOSTNAME%/}/api/v3"

if [ ! -f "$OBJECTS" ]; then
  echo "ERROR: $OBJECTS is missing (02-authentik-setup.sh must run first)"
  exit 1
fi

if [ ! -f "$SEED" ]; then
  echo "ERROR: seed file not found at $SEED"
  exit 1
fi

AK_PUBLIC_URL=$(jq -r '.public_url' "$OBJECTS")
OIDC_PROVIDER_PK=$(jq -r '.oidc.provider_pk' "$OBJECTS")
OIDC_APP_SLUG=$(jq -r '.oidc.app_slug' "$OBJECTS")
OIDC_CLIENT_ID=$(jq -r '.oidc.client_id' "$OBJECTS")
OIDC_CLIENT_SECRET=$(jq -r '.oidc.client_secret' "$OBJECTS")
RUNAI_SCOPE_NAME=$(jq -r '.oidc.scope' "$OBJECTS")
SAML_PROVIDER_PK=$(jq -r '.saml.provider_pk' "$OBJECTS")
SAML_APP_SLUG=$(jq -r '.saml.app_slug' "$OBJECTS")

RUNAI_CTRL_PLANE_URL="${RUNAI_CTRL_PLANE_URL%/}"

api_code() {
  _method="$1"; _path="$2"; _body="${3:-}"
  if [ -n "$_body" ]; then
    curl -sS -o "$RESP" -w '%{http_code}' -X "$_method" "$AK_API$_path" \
      -H "Authorization: Bearer $AK_TOKEN" \
      -H 'Content-Type: application/json' \
      -H 'Accept: application/json' \
      --data "$_body"
  else
    curl -sS -o "$RESP" -w '%{http_code}' -X "$_method" "$AK_API$_path" \
      -H "Authorization: Bearer $AK_TOKEN" -H 'Accept: application/json'
  fi
}

ok_code() {
  case "$1" in
    200|201|204) return 0 ;;
    *) return 1 ;;
  esac
}

# JSON is piped into jq with printf, never echo: role descriptions arrive with
# "\n" in them, and the echo of a POSIX shell (macOS /bin/sh, dash, busybox)
# expands those into real newlines, which makes the document invalid.
# A non-2xx answer prints a diagnostic on stderr and nothing on stdout, rather
# than letting an HTML error page reach jq as if it were the payload. That is
# how a moved endpoint used to surface as "returned no roles" instead of 404.
runai_get() {
  _body=$(mktemp)
  _code=$(curl -s --connect-timeout 10 --max-time 60 -o "$_body" -w '%{http_code}' \
    "$RUNAI_CTRL_PLANE_URL$1" \
    -H 'accept: application/json, text/plain, */*' \
    -H "authorization: Bearer $RUNAI_TOKEN")
  if ! ok_code "$_code"; then
    echo "  ! GET $1 returned HTTP $_code" >&2
    head -c 200 "$_body" >&2
    echo >&2
    rm -f "$_body"
    return 1
  fi
  # A path this release does not serve can still answer 200 with the web
  # console's HTML instead of 404, so a 2xx that is not JSON is a failure too.
  if [ -s "$_body" ] && ! jq empty "$_body" >/dev/null 2>&1; then
    echo "  ! GET $1 answered HTTP $_code but not JSON; this release may not serve it" >&2
    head -c 200 "$_body" >&2
    echo >&2
    rm -f "$_body"
    return 1
  fi
  cat "$_body"
  rm -f "$_body"
  return 0
}

runai_post() {
  curl -s -o /tmp/runai_resp.json -w '%{http_code}' -X POST "$RUNAI_CTRL_PLANE_URL$1" \
    -H 'accept: application/json, text/plain, */*' \
    -H "authorization: Bearer $RUNAI_TOKEN" \
    -H 'Content-Type: application/json' \
    --data "$2"
}

# List endpoints answer either with a bare array or with the array wrapped in an
# envelope, and the key differs per endpoint and per release.
# Empty input counts as an empty list: runai_get prints nothing when the request
# failed, and a caller testing the length must see 0 rather than an empty string.
flatten_list() {
  _list=$(jq -c 'if type == "array" then .
                 else (.projects // .accessRules // .rules // .roles // .data // []) end' 2>/dev/null) \
    || _list=""
  [ -n "$_list" ] || _list='[]'
  printf '%s\n' "$_list"
}

# Step 1: Authenticate with Run:AI
echo ""
echo "[1/5] Authenticating with Run:AI Control Plane..."
RUNAI_TOKEN=$(curl -s -X POST "$RUNAI_CTRL_PLANE_URL/api/v1/token" \
  --header 'accept: application/json, text/plain, */*' \
  --header 'Content-Type: application/json' \
  --data-raw "{
    \"grantType\": \"password\",
    \"clientID\": \"cli\",
    \"username\": \"$RUNAI_ADMIN_USERNAME\",
    \"password\": \"$RUNAI_ADMIN_PASSWORD\"}" | jq -r .accessToken)

if [ -z "$RUNAI_TOKEN" ] || [ "$RUNAI_TOKEN" = "null" ]; then
  echo "ERROR: Failed to obtain Run:AI token"
  exit 1
fi

echo "✓ Successfully obtained Run:AI token"

# Step 2: Create IDP
echo ""
echo "[2/5] Creating IDP configuration..."

IDP_TYPE_LOWER=$(printf '%s\n' "$RUNAI_IDP_TYPE" | tr '[:upper:]' '[:lower:]')
echo "IDP type: $RUNAI_IDP_TYPE"

select_idp() {
  jq -c --arg t "$IDP_TYPE_LOWER" '
    if type == "array" then
      (map(select(.type == $t)) | .[0]) // .[0] // {}
    else
      {}
    end'
}

echo "Checking if IDP already exists..."
EXISTING_IDPS=$(curl -s "$RUNAI_CTRL_PLANE_URL/api/v1/idps" \
  -H "authorization: Bearer $RUNAI_TOKEN")
IDP_EXISTS=$(printf '%s\n' "$EXISTING_IDPS" | jq -r 'length')

if [ "$IDP_EXISTS" != "0" ] && [ "$IDP_EXISTS" != "null" ]; then
  # Run:AI serves one IDP at a time. Reusing an IDP of the other protocol would
  # silently wire this provider to the wrong broker alias, so stop instead.
  EXISTING_TYPE=$(printf '%s\n' "$EXISTING_IDPS" | jq -r '[.[]?.type] | join(",")')
  if ! printf '%s\n' "$EXISTING_IDPS" | jq -e --arg t "$IDP_TYPE_LOWER" 'any(.[]?; .type == $t)' >/dev/null; then
    echo "ERROR: the control plane already has a '$EXISTING_TYPE' IDP, but '$IDP_TYPE_LOWER' was requested"
    echo "Run:AI allows one IDP at a time. Remove the existing one first:"
    echo "  ./cleanup.sh --integration-only"
    exit 1
  fi
  echo "✓ IDP already exists. Skipping IDP creation."
  IDP_OBJECT=$(printf '%s\n' "$EXISTING_IDPS" | select_idp)
else
  echo "No IDP found. Creating IDP..."

  if [ "$RUNAI_IDP_TYPE" = "OIDC" ]; then
    echo "Creating OIDC IDP..."

    if [ -z "$OIDC_CLIENT_SECRET" ] || [ "$OIDC_CLIENT_SECRET" = "null" ]; then
      echo "ERROR: No client secret recorded for provider $OIDC_PROVIDER_PK"
      exit 1
    fi

    DISCOVER_DOCUMENT_URL="$AK_PUBLIC_URL/application/o/$OIDC_APP_SLUG/.well-known/openid-configuration"
    echo "Discovery document: $DISCOVER_DOCUMENT_URL"

    # The Run:AI claim mappers live in a dedicated scope mapping, so that scope
    # has to be requested alongside openid or the claims are never emitted.
    IDP_BODY=$(jq -n \
      --arg url "$DISCOVER_DOCUMENT_URL" \
      --arg cid "$OIDC_CLIENT_ID" \
      --arg secret "$OIDC_CLIENT_SECRET" \
      --arg scope "$RUNAI_SCOPE_NAME" \
      '{type: "oidc",
        oidcData: {discoverDocumentUrl: $url, clientId: $cid, clientSecret: $secret,
                   scopes: ["openid", "profile", "email", $scope], mandatoryClaim: null},
        mappers: {uid: "UID", gid: "GID", groups: "GROUPS",
                  supplementaryGroups: "SUPPLEMENTARYGROUPS", email: "email"}}')

    HTTP_CODE=$(curl -s -o /tmp/idp_response.json -w "%{http_code}" -X POST "$RUNAI_CTRL_PLANE_URL/api/v1/idps" \
      --header 'accept: application/json, text/plain, */*' \
      --header 'Content-Type: application/json' \
      --header "authorization: Bearer $RUNAI_TOKEN" \
      --data "$IDP_BODY")

    if [ "$HTTP_CODE" = "201" ] || [ "$HTTP_CODE" = "200" ]; then
      echo "✓ OIDC IDP created successfully"
      IDP_OBJECT=$(jq -c '.' /tmp/idp_response.json 2>/dev/null || echo '{}')
    else
      echo "ERROR: Failed to create OIDC IDP (HTTP $HTTP_CODE)"
      cat /tmp/idp_response.json
      exit 1
    fi

  elif [ "$RUNAI_IDP_TYPE" = "SAML" ]; then
    echo "Creating SAML IDP..."

    # Fetch over the public URL so the SSO endpoints inside the metadata are the
    # ones the browser can reach, then send it as a file: the control plane's
    # own metadataXmlUrl fetch is a server-side hop that 504s when authentik is
    # on another cluster.
    XML_METADATA_URL="$AK_PUBLIC_URL/application/saml/$SAML_APP_SLUG/metadata/"
    echo "Fetching SAML metadata from $XML_METADATA_URL ..."
    # That URL 302-redirects to the API download endpoint, so follow redirects
    # rather than reading the empty body of the redirect itself.
    METADATA_XML=$(curl -sSL "$XML_METADATA_URL" || true)

    if ! printf '%s\n' "$METADATA_XML" | grep -q EntityDescriptor; then
      echo "Public metadata URL did not return a descriptor; trying the API endpoint..."
      # Depending on the release this answers with raw XML or with the XML
      # wrapped in a JSON object, so accept either.
      METADATA_RAW=$(curl -sSL "$AK_PUBLIC_URL/api/v3/providers/saml/$SAML_PROVIDER_PK/metadata/" \
        -H "Authorization: Bearer $AK_TOKEN" || true)
      METADATA_XML=$(printf '%s' "$METADATA_RAW" | jq -r '.metadata // empty' 2>/dev/null || true)
      if [ -z "$METADATA_XML" ]; then
        METADATA_XML="$METADATA_RAW"
      fi
    fi

    if [ -z "$METADATA_XML" ] || ! printf '%s\n' "$METADATA_XML" | grep -q EntityDescriptor; then
      echo "ERROR: Failed to fetch SAML metadata from authentik"
      printf '%s\n' "$METADATA_XML" | head -c 500
      echo
      exit 1
    fi

    METADATA_B64=$(printf '%s' "$METADATA_XML" | base64 | tr -d '\n')
    IDP_BODY=$(jq -n --arg b64 "$METADATA_B64" '{
        mappers: {uid: "UID", gid: "GID", groups: "GROUPS",
                  supplementaryGroups: "SUPPLEMENTARYGROUPS", email: "email"},
        type: "saml",
        samlData: {metadataXmlUrl: "", metadataXmlFile: $b64,
                   fileName: "idp-metadata.xml", metadataXmlType: "file"}}')

    HTTP_CODE=$(curl -s -o /tmp/idp_response.json -w "%{http_code}" -X POST "$RUNAI_CTRL_PLANE_URL/api/v1/idps" \
      --header 'accept: application/json, text/plain, */*' \
      --header 'Content-Type: application/json' \
      --header "authorization: Bearer $RUNAI_TOKEN" \
      --data "$IDP_BODY")

    if [ "$HTTP_CODE" = "201" ] || [ "$HTTP_CODE" = "200" ]; then
      echo "✓ SAML IDP created successfully"
      IDP_OBJECT=$(jq -c '.' /tmp/idp_response.json 2>/dev/null || echo '{}')
    else
      echo "ERROR: Failed to create SAML IDP (HTTP $HTTP_CODE)"
      cat /tmp/idp_response.json
      exit 1
    fi

  else
    echo "ERROR: Invalid RUNAI_IDP_TYPE value: '$RUNAI_IDP_TYPE'"
    echo "RUNAI_IDP_TYPE must be either 'OIDC' or 'SAML'"
    exit 1
  fi
fi

# Step 3: Point the authentik provider at the broker endpoint the control plane
# generated. The alias is random (e.g. oidc-78bd78) and cannot be known before
# the IDP exists, which is why the provider is seeded with a placeholder.
echo ""
echo "[3/5] Aligning authentik provider with the IDP broker redirect URI..."

IDP_ALIAS=$(printf '%s\n' "$IDP_OBJECT" | jq -r '.alias // empty')

if [ -z "$IDP_ALIAS" ]; then
  echo "Alias missing from the create response. Reading the IDP back from the control plane..."
  IDP_OBJECT=$(curl -s "$RUNAI_CTRL_PLANE_URL/api/v1/idps" \
    -H "authorization: Bearer $RUNAI_TOKEN" | select_idp)
  IDP_ALIAS=$(printf '%s\n' "$IDP_OBJECT" | jq -r '.alias // empty')
fi

if [ -z "$IDP_ALIAS" ]; then
  echo "ERROR: Could not determine the IDP alias from the control plane"
  echo "$IDP_OBJECT"
  exit 1
fi

REPORTED_REDIRECT_URI=$(printf '%s\n' "$IDP_OBJECT" | jq -r '.redirectUri // empty')
if [ -n "$REPORTED_REDIRECT_URI" ]; then
  IDP_REDIRECT_URI=$(printf '%s\n' "$REPORTED_REDIRECT_URI" | \
    sed "s|/broker/[^/]*/endpoint|/broker/$IDP_ALIAS/endpoint|")
else
  IDP_REDIRECT_URI="$RUNAI_CTRL_PLANE_URL/auth/realms/runai/broker/$IDP_ALIAS/endpoint"
fi

case "$IDP_REDIRECT_URI" in
  *RUNAI_IDP_ALIAS_PLACEHOLDER*)
    echo "ERROR: Failed to resolve the broker redirect URI, alias placeholder still present"
    echo "Resolved URI: $IDP_REDIRECT_URI"
    exit 1
    ;;
esac

echo "IDP alias: $IDP_ALIAS"
echo "Broker redirect URI: $IDP_REDIRECT_URI"

if [ "$RUNAI_IDP_TYPE" = "OIDC" ]; then
  echo "Updating OAuth2 provider $OIDC_PROVIDER_PK ..."
  PATCH_BODY=$(jq -n --arg u "$IDP_REDIRECT_URI" \
    '{redirect_uris: [{matching_mode: "strict", url: $u, redirect_uri_type: "authorization"},
                      {matching_mode: "strict", url: ($u + "/logout_response"), redirect_uri_type: "logout"}]}')
  HTTP_CODE=$(api_code PATCH "/providers/oauth2/$OIDC_PROVIDER_PK/" "$PATCH_BODY")
  if ! ok_code "$HTTP_CODE"; then
    PATCH_BODY=$(jq -n --arg u "$IDP_REDIRECT_URI" '{redirect_uris: $u}')
    HTTP_CODE=$(api_code PATCH "/providers/oauth2/$OIDC_PROVIDER_PK/" "$PATCH_BODY")
  fi
  if ok_code "$HTTP_CODE"; then
    echo "✓ Redirect URI set to the '$IDP_ALIAS' broker endpoint"
  else
    echo "ERROR: Failed to update OAuth2 provider (HTTP $HTTP_CODE)"
    cat "$RESP"
    exit 1
  fi
else
  echo "Updating SAML provider $SAML_PROVIDER_PK ..."
  PATCH_BODY=$(jq -n --arg u "$IDP_REDIRECT_URI" '{acs_url: $u}')
  HTTP_CODE=$(api_code PATCH "/providers/saml/$SAML_PROVIDER_PK/" "$PATCH_BODY")
  if ok_code "$HTTP_CODE"; then
    echo "✓ ACS URL set to the '$IDP_ALIAS' broker endpoint"
  else
    echo "ERROR: Failed to update SAML provider (HTTP $HTTP_CODE)"
    cat "$RESP"
    exit 1
  fi
fi

# Step 4: one project per team listed in the seed
echo ""
echo "[4/5] Creating projects from $SEED ..."

echo "Fetching cluster and department information..."
CLUSTER_DATA=$(runai_get /api/v1/org-unit/departments || true)

CLUSTER_UUID=$(printf '%s\n' "$CLUSTER_DATA" | jq -r '.departments[0].clusterId')
DEPARTMENT_ID=$(printf '%s\n' "$CLUSTER_DATA" | jq -r '.departments[0].id')

if [ -z "$CLUSTER_UUID" ] || [ "$CLUSTER_UUID" = "null" ] || [ -z "$DEPARTMENT_ID" ] || [ "$DEPARTMENT_ID" = "null" ]; then
  echo "ERROR: Failed to get cluster or department information"
  echo "Cluster data: $CLUSTER_DATA"
  exit 1
fi

echo "Cluster UUID: $CLUSTER_UUID"
echo "Department ID: $DEPARTMENT_ID"

jq -c '.runai.projects[]?' "$SEED" > /tmp/seed_projects
if [ ! -s /tmp/seed_projects ]; then
  echo "ERROR: $SEED has no .runai.projects[] to create"
  exit 1
fi

# Every list endpoint defaults to 50 entries and rejects a limit above 500.
EXISTING_PROJECTS=$(runai_get '/api/v1/org-unit/projects?limit=500' | flatten_list)

# name -> id, so the access rules below can resolve a project scope without
# asking the control plane again.
: > /tmp/project_ids.map

while IFS= read -r proj; do
  pname=$(printf '%s\n' "$proj" | jq -r '.name // empty')
  [ -n "$pname" ] || continue
  pdesc=$(printf '%s\n' "$proj" | jq -r '.description // ""')
  pgpu=$(printf '%s\n' "$proj" | jq -r '.gpuDeserved // 1')

  pid=$(printf '%s\n' "$EXISTING_PROJECTS" | jq -r --arg n "$pname" \
    '[.[]? | select(.name == $n) | .id] | first // empty')

  if [ -n "$pid" ]; then
    echo "  = project '$pname' already exists (id $pid)"
  else
    # Node pool 'default'/100000 is the pool every cluster starts with; a lab
    # cluster has no other.
    body=$(jq -n \
      --arg cluster "$CLUSTER_UUID" \
      --arg parent "$DEPARTMENT_ID" \
      --arg name "$pname" \
      --arg desc "$pdesc" \
      --argjson gpu "$pgpu" \
      '{clusterId: $cluster,
        parentId: $parent,
        name: $name,
        description: $desc,
        resources: [{nodePool: {name: "default", id: "100000"},
                     gpu: {deserved: $gpu, limit: -1}}],
        schedulingRules: {trainingJobTimeLimitSeconds: null,
                          interactiveJobTimeLimitSeconds: null}}')
    code=$(runai_post /api/v1/org-unit/projects "$body")
    if ! ok_code "$code"; then
      echo "ERROR: Failed to create project '$pname' (HTTP $code)"
      cat /tmp/runai_resp.json
      exit 1
    fi
    pid=$(jq -r '.id // empty' /tmp/runai_resp.json)
    if [ -z "$pid" ]; then
      echo "ERROR: project '$pname' was created but the response carried no id"
      cat /tmp/runai_resp.json
      exit 1
    fi
    echo "  + project '$pname' (id $pid, ${pgpu} GPU deserved)"
  fi

  printf '%s\t%s\n' "$pname" "$pid" >> /tmp/project_ids.map
done < /tmp/seed_projects

# Step 5: bind the seeded groups to Run:AI roles
echo ""
echo "[5/5] Creating access rules from $SEED ..."

# The roles API is v2 from control plane 3.0 onwards and answers 404 on v1
# there, while 2.26 and earlier serve v1 only. Try both so one seed covers both.
# The list is paginated with a default limit of 50, which a tenant that has
# added custom roles can exceed.
ROLES_API=""
ROLES_PROBE_LOG=$(mktemp)
for path in /api/v2/authorization/roles /api/v1/authorization/roles; do
  # Probing: the 404 the wrong version answers with is expected here, so the
  # diagnostics are held back and only shown if no version works at all.
  ROLES=$(runai_get "$path?limit=500" 2>>"$ROLES_PROBE_LOG" | flatten_list)
  if [ "$(printf '%s\n' "$ROLES" | jq -r 'length')" != "0" ]; then
    ROLES_API="$path"
    break
  fi
done

if [ -z "$ROLES_API" ]; then
  echo "ERROR: neither /api/v2/authorization/roles nor /api/v1/authorization/roles"
  echo "       returned any roles; cannot resolve any role id"
  cat "$ROLES_PROBE_LOG"
  rm -f "$ROLES_PROBE_LOG"
  exit 1
fi
rm -f "$ROLES_PROBE_LOG"
echo "Roles resolved from $ROLES_API"

EXISTING_RULES=$(runai_get '/api/v1/authorization/access-rules?limit=500' | flatten_list)

# The roles the control plane still serves but has deprecated. They answer to
# /authorization/roles like any other, so nothing stops a seed from binding one;
# this list is what makes that impossible. From the 2.26 control plane's own
# legacy set (control-plane/authorization/.../static-legacy-roles). 3.0 marks
# them with a "deprecated" field as well, which role_id_for honours; the list
# stays for the releases that do not send it.
DEPRECATED_ROLES='["research manager","l1 researcher","l2 researcher","ml engineer",
                   "environment administrator","credentials administrator",
                   "data source administrator","compute resource administrator",
                   "template administrator","data volume administrator"]'

# Role ids are database identities handed out when the control plane seeds its
# predefined roles, so they are resolved by name here rather than hardcoded. The
# seed may list several candidate names for a role that was renamed between
# releases; deprecated roles and anything the control plane itself has renamed to
# "(Legacy)" are skipped.
role_id_for() {
  printf '%s\n' "$ROLES" | jq -r --argjson names "$1" --argjson legacy "$DEPRECATED_ROLES" '
    ($names | map(ascii_downcase)) as $want
    | [.[]? | select((.deprecated // false) | not)
            | select((.effectiveEnabled // true))
            | select((.name // "") | test("\\(Legacy\\)"; "i") | not)
            | ((.name // "") | ascii_downcase) as $n
            | select($legacy | index($n) | not)
            | select($want | index($n)) | .id]
    | first // empty'
}

# Nothing exposes the tenant id on its own, but the control plane always ships
# with its initial administrator bound at tenant scope.
TENANT_ID=$(printf '%s\n' "$EXISTING_RULES" | jq -r \
  '[.[]? | select(.scopeType == "tenant") | .scopeId] | first // empty')

jq -c '.runai.accessRules[]?' "$SEED" > /tmp/seed_rules

rules_created=0
rules_skipped=0

while IFS= read -r rule; do
  rgroup=$(printf '%s\n' "$rule" | jq -r '.group // empty')
  [ -n "$rgroup" ] || continue
  rscope=$(printf '%s\n' "$rule" | jq -r '.scopeType // "project"')
  rnames=$(printf '%s\n' "$rule" | jq -c 'if (.role | type) == "array" then .role else [.role] end')
  rlabel=$(printf '%s\n' "$rnames" | jq -r '.[0]')

  role_id=$(role_id_for "$rnames")
  if [ -z "$role_id" ]; then
    echo "  ! no role named $(printf '%s\n' "$rnames" | jq -r 'join(" / ")') on this control plane; skipping '$rgroup'"
    echo "    available roles: $(printf '%s\n' "$ROLES" | jq -r '[.[]?.name] | join(", ")')"
    rules_skipped=$((rules_skipped + 1))
    continue
  fi

  case "$rscope" in
    project)
      pname=$(printf '%s\n' "$rule" | jq -r '.project // empty')
      scope_id=$(awk -F'\t' -v n="$pname" '$1 == n {print $2}' /tmp/project_ids.map)
      scope_label="project '$pname'"
      ;;
    department)
      scope_id="$DEPARTMENT_ID"
      scope_label="department $DEPARTMENT_ID"
      ;;
    tenant)
      scope_id="$TENANT_ID"
      scope_label="tenant $TENANT_ID"
      ;;
    *)
      echo "  ! unsupported scopeType '$rscope' for '$rgroup'; skipping"
      rules_skipped=$((rules_skipped + 1))
      continue
      ;;
  esac

  if [ -z "$scope_id" ]; then
    echo "  ! could not resolve the $rscope scope for '$rgroup'; skipping"
    rules_skipped=$((rules_skipped + 1))
    continue
  fi

  existing=$(printf '%s\n' "$EXISTING_RULES" | jq -r \
    --arg s "$scope_id" --arg g "$rgroup" --argjson r "$role_id" \
    '[.[]? | select(.scopeId == $s and .subjectId == $g and .roleId == $r) | .id] | first // empty')
  if [ -n "$existing" ]; then
    echo "  = '$rgroup' is already $rlabel on $scope_label"
    continue
  fi

  body=$(jq -n --arg s "$scope_id" --arg st "$rscope" --arg g "$rgroup" --argjson r "$role_id" \
    '{scopeId: $s, scopeType: $st, subjectId: $g, subjectType: "group", roleId: $r}')
  code=$(runai_post /api/v1/authorization/access-rules "$body")
  if ok_code "$code"; then
    echo "  + '$rgroup' granted $rlabel on $scope_label"
    rules_created=$((rules_created + 1))
  else
    echo "ERROR: Failed to grant '$rgroup' $rlabel on $scope_label (HTTP $code)"
    cat /tmp/runai_resp.json
    exit 1
  fi
done < /tmp/seed_rules

# Every rule being skipped means the seed and this control plane disagree about
# role names or scopes, which leaves the IDP wired up but nobody authorised.
if [ "$rules_created" -eq 0 ] && [ "$rules_skipped" -gt 0 ]; then
  echo ""
  echo "ERROR: none of the $rules_skipped access rules in $SEED could be applied"
  exit 1
fi
if [ "$rules_skipped" -gt 0 ]; then
  echo ""
  echo "WARNING: $rules_skipped access rule(s) were skipped; the users in those groups can sign in but have no permissions"
fi

echo ""
echo "======================================"
echo "RUN:AI SETUP COMPLETE"
echo "======================================"
