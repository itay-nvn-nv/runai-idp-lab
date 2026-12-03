#!/bin/bash

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

MODE="${1:-}"
SKIP_RUNAI=false

usage() {
    echo "Usage: $0 [--integration-only | --all]"
    echo ""
    echo "  --integration-only  Remove the Run:AI IDP, projects, and access rules."
    echo "                      Keeps the standalone authentik instance."
    echo "  --all               Delete the authentik namespace (default)."
}

confirm_cleanup() {
    print_section "Cleanup Confirmation"

    if [ "$MODE" = "integration-only" ]; then
        print_warning "This will DELETE the Run:AI integration only:"
        echo ""
        echo "  Run:AI resources:"
        echo "    - Access rules held by the seeded groups"
        echo "    - Projects listed in realm.json"
        echo "    - IDP configuration"
        echo ""
        echo "  authentik stays running. Provider redirect URIs are left as-is."
    else
        print_warning "This will DELETE the standalone authentik install:"
        echo ""
        echo "  Kubernetes:"
        echo "    - Namespace: $NAMESPACE (Helm release '$HELM_RELEASE', jobs, secrets)"
        if [ "$EXPOSE_MODE" = "gateway" ]; then
            echo "    - HTTPRoute 'authentik-httproute'${GATEWAY_NAME:+ on gateway $GATEWAY_NAMESPACE/$GATEWAY_NAME}"
        fi
        echo ""
        echo "  Run:AI (if this instance was integrated):"
        echo "    - Access rules held by the seeded groups"
        echo "    - Projects listed in realm.json"
        echo "    - IDP configuration"
        echo ""
        print_warning "This operation CANNOT be undone!"
    fi
    echo ""

    if [ -n "$AUTHENTIK_FORCE" ]; then
        print_info "AUTHENTIK_FORCE is set; skipping prompt"
        return 0
    fi

    local confirmation
    read -r -p "Are you sure you want to proceed? Type 'yes' to confirm: " confirmation
    if [ "$confirmation" != "yes" ]; then
        print_info "Cleanup cancelled by user"
        exit 0
    fi
}

load_runai_from_secret() {
    print_section "Gathering Run:AI Credentials"

    if ! kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; then
        print_warning "Namespace '$NAMESPACE' not found; nothing to clean up on the cluster"
        SKIP_RUNAI=true
        return 0
    fi

    if ! resource_exists secret runai-ctrl-plane-data; then
        print_info "No integration secret found; skipping Run:AI API cleanup"
        SKIP_RUNAI=true
        return 0
    fi

    RUNAI_ADMIN_USERNAME="$(get_secret_value runai-ctrl-plane-data RUNAI_ADMIN_USERNAME)"
    RUNAI_ADMIN_PASSWORD="$(get_secret_value runai-ctrl-plane-data RUNAI_ADMIN_PASSWORD)"
    RUNAI_CTRL_PLANE_URL="$(get_secret_value runai-ctrl-plane-data RUNAI_CTRL_PLANE_URL)"

    if is_placeholder_url "$RUNAI_CTRL_PLANE_URL"; then
        print_info "Run:AI was never integrated (placeholder URL still set)"
        SKIP_RUNAI=true
        return 0
    fi

    if [ -z "$RUNAI_ADMIN_USERNAME" ] || [ -z "$RUNAI_ADMIN_PASSWORD" ] || [ -z "$RUNAI_CTRL_PLANE_URL" ]; then
        print_warning "Incomplete Run:AI credentials; skipping Run:AI API cleanup"
        SKIP_RUNAI=true
        return 0
    fi

    print_success "Will clean Run:AI resources at $RUNAI_CTRL_PLANE_URL"
}

# Reads a Run:AI list endpoint and applies $3 to the body. A non-2xx answer, or
# a 2xx whose body is not JSON — which is how a control plane answers a path it
# does not serve, 200 and the web console's HTML rather than a 404 — is reported
# and counted, so an endpoint that moves in a later release cannot read as
# nothing left to delete. Prints an empty list in that case so teardown carries
# on with the objects it can see.
runai_api_list() {
    local token="$1" path="$2" filter="$3"
    local body code
    body=$(mktemp)
    # curl itself fails on a refused connection or a timeout, which must not
    # abort a teardown under set -e; 000 then falls through to the report below.
    code=$(curl -s --connect-timeout 10 --max-time 30 -o "$body" -w '%{http_code}' \
        "$RUNAI_CTRL_PLANE_URL$path" \
        -H 'accept: application/json, text/plain, */*' \
        -H "authorization: Bearer $token") || code="000"

    if [ "$code" != "200" ]; then
        print_warning "GET $path returned HTTP $code; cannot tell what is there" >&2
        rm -f "$body"
        echo '[]'
        return 1
    fi

    if [ -s "$body" ] && ! jq empty "$body" >/dev/null 2>&1; then
        print_warning "GET $path answered HTTP $code but not JSON; this release may not serve it" >&2
        rm -f "$body"
        echo '[]'
        return 1
    fi

    jq -c "$filter" "$body"
    rm -f "$body"
}

delete_runai_resources() {
    if [ "$SKIP_RUNAI" = true ]; then
        print_warning "Skipping Run:AI resource cleanup"
        return 0
    fi

    local list_failed=0

    if ! command_exists curl; then
        print_warning "curl is not installed; skipping Run:AI API cleanup"
        return 0
    fi

    print_section "Deleting Run:AI Resources"

    local token_response runai_token
    token_response=$(curl -s -f --connect-timeout 10 --max-time 30 -X POST "$RUNAI_CTRL_PLANE_URL/api/v1/token" \
        --header 'accept: application/json, text/plain, */*' \
        --header 'Content-Type: application/json' \
        --data-raw "{
            \"grantType\": \"password\",
            \"clientID\": \"cli\",
            \"username\": \"$RUNAI_ADMIN_USERNAME\",
            \"password\": \"$RUNAI_ADMIN_PASSWORD\"}" 2>&1) || {
        print_error "Failed to connect to Run:AI API"
        print_warning "Skipping Run:AI resource cleanup"
        return 0
    }

    runai_token=$(echo "$token_response" | jq -r '.accessToken // empty' 2>/dev/null)
    if [ -z "$runai_token" ]; then
        print_error "Failed to authenticate with Run:AI"
        print_warning "Skipping Run:AI resource cleanup"
        return 0
    fi
    print_success "Authenticated with Run:AI"

    # The projects and the groups that hold permissions on them are whatever the
    # seed asked integrate to create, so read them back from the same file.
    local seeded_groups seeded_projects
    seeded_groups=$(jq -c '[.groups[]?.name]' "$SCRIPT_DIR/realm.json" 2>/dev/null || echo '[]')
    seeded_projects=$(jq -r '.runai.projects[]?.name' "$SCRIPT_DIR/realm.json" 2>/dev/null || true)

    print_info "Deleting access rules for the seeded groups..."
    local existing_rules rule_ids http_code
    # Listing defaults to 50 entries, which would leave the rest behind.
    existing_rules=$(runai_api_list "$runai_token" '/api/v1/authorization/access-rules?limit=500' \
        'if type == "array" then . else (.accessRules // .rules // .data // []) end') || list_failed=1

    rule_ids=$(echo "$existing_rules" | jq -r --argjson subjects "$seeded_groups" \
        '.[]? | select(.subjectType == "group") | select(.subjectId as $s | $subjects | index($s)) | .id')

    if [ -n "$rule_ids" ]; then
        while IFS= read -r rule_id; do
            if [ -n "$rule_id" ] && [ "$rule_id" != "null" ]; then
                http_code=$(curl -s --connect-timeout 10 --max-time 30 -o /dev/null -w "%{http_code}" -X DELETE \
                    "$RUNAI_CTRL_PLANE_URL/api/v1/authorization/access-rules/$rule_id" \
                    -H "authorization: Bearer $runai_token")
                if [ "$http_code" = "200" ] || [ "$http_code" = "204" ]; then
                    print_success "Deleted access rule: $rule_id"
                else
                    print_warning "Failed to delete access rule: $rule_id (HTTP $http_code)"
                fi
            fi
        done <<< "$rule_ids"
    else
        print_info "No access rules found for the seeded groups"
    fi

    local existing_projects project_id project_name
    existing_projects=$(runai_api_list "$runai_token" '/api/v1/org-unit/projects?limit=500' \
        'if type == "array" then . else (.projects // .data // []) end') || list_failed=1

    while IFS= read -r project_name; do
        [ -n "$project_name" ] || continue
        project_id=$(echo "$existing_projects" | jq -r --arg n "$project_name" \
            '[.[]? | select(.name == $n) | .id] | first // empty')
        if [ -z "$project_id" ]; then
            print_info "Project '$project_name' not found"
            continue
        fi
        http_code=$(curl -s --connect-timeout 10 --max-time 30 -o /dev/null -w "%{http_code}" -X DELETE \
            "$RUNAI_CTRL_PLANE_URL/api/v1/org-unit/projects/$project_id" \
            -H "authorization: Bearer $runai_token")
        if [ "$http_code" = "200" ] || [ "$http_code" = "204" ]; then
            print_success "Deleted project '$project_name'"
        else
            print_warning "Failed to delete project '$project_name' (HTTP $http_code)"
        fi
    done <<< "$seeded_projects"

    print_info "Deleting IDP configuration..."
    local idp_list idp_aliases http_code
    # Run:AI only serves one IDP at a time, but delete every one that is
    # registered so switching between OIDC and SAML starts from a clean slate.
    idp_list=$(runai_api_list "$runai_token" '/api/v1/idps' \
        'if type == "array" then . else (.idps // .data // []) end') || list_failed=1
    idp_aliases=$(echo "$idp_list" | jq -r '.[]?.alias // empty' 2>/dev/null)

    if [ -n "$idp_aliases" ]; then
        while IFS= read -r idp_alias; do
            [ -n "$idp_alias" ] || continue
            http_code=$(curl -s --connect-timeout 10 --max-time 30 -o /dev/null -w "%{http_code}" -X DELETE \
                "$RUNAI_CTRL_PLANE_URL/api/v1/idps/$idp_alias" \
                -H "authorization: Bearer $runai_token")
            if [ "$http_code" = "200" ] || [ "$http_code" = "204" ]; then
                print_success "Deleted IDP '$idp_alias'"
            else
                print_warning "Failed to delete IDP '$idp_alias' (HTTP $http_code)"
            fi
        done <<< "$idp_aliases"
    else
        print_info "No IDP found"
    fi

    if [ "$list_failed" -ne 0 ]; then
        print_error "Run:AI cleanup is incomplete: an endpoint above could not be read,"
        print_error "so objects of that kind may still exist on the control plane."
        print_info "Check them in the UI, or re-run once the control plane is reachable."
    fi
}

reset_integration_secret() {
    if ! resource_exists secret runai-ctrl-plane-data; then
        return 0
    fi

    print_section "Resetting Integration Secret"
    local ak_token ak_hostname
    ak_token="$(get_secret_value runai-ctrl-plane-data AK_TOKEN)"
    ak_hostname="$(get_secret_value runai-ctrl-plane-data AK_PUBLIC_URL)"

    kubectl -n "$NAMESPACE" create secret generic runai-ctrl-plane-data \
        --from-literal=AK_TOKEN="$ak_token" \
        --from-literal=AK_HOSTNAME="$ak_hostname" \
        --from-literal=AK_PUBLIC_URL="$ak_hostname" \
        --from-literal=OIDC_APP_SLUG="$OIDC_APP_SLUG" \
        --from-literal=SAML_APP_SLUG="$SAML_APP_SLUG" \
        --from-literal=OIDC_CLIENT_ID="$OIDC_CLIENT_ID" \
        --from-literal=RUNAI_SCOPE_NAME="$RUNAI_SCOPE_NAME" \
        --from-literal=RUNAI_CTRL_PLANE_URL="$PLACEHOLDER_RUNAI_CTRL_PLANE_URL" \
        --from-literal=RUNAI_ADMIN_USERNAME=placeholder \
        --from-literal=RUNAI_ADMIN_PASSWORD=placeholder \
        --from-literal=RUNAI_IDP_TYPE=OIDC \
        --dry-run=client -o yaml | kubectl apply -f -

    delete_if_exists job authentik-idp-integrate-runai
    print_success "Run:AI fields restored to placeholders"
}

# The HTTPRoute is namespaced and would go with the namespace anyway, but
# detaching it first makes the gateway stop advertising the hostname straight
# away rather than answering for a backend that is being torn down.
delete_exposure() {
    if ! kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; then
        return 0
    fi

    if kubectl -n "$NAMESPACE" get httproute authentik-httproute >/dev/null 2>&1; then
        print_section "Detaching from Gateway"
        print_info "Deleting HTTPRoute 'authentik-httproute'${GATEWAY_NAME:+ from gateway $GATEWAY_NAMESPACE/$GATEWAY_NAME}"
        kubectl -n "$NAMESPACE" delete httproute authentik-httproute \
            --ignore-not-found --timeout=60s || true
        print_success "HTTPRoute removed"
    fi
}

delete_namespace() {
    delete_exposure

    print_section "Deleting Namespace '$NAMESPACE'"
    if ! kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; then
        print_info "Namespace already gone"
        return 0
    fi
    if command_exists helm && helm status "$HELM_RELEASE" -n "$NAMESPACE" >/dev/null 2>&1; then
        print_info "Uninstalling Helm release '$HELM_RELEASE'"
        helm uninstall "$HELM_RELEASE" -n "$NAMESPACE" --wait --timeout 5m || true
    fi
    kubectl delete namespace "$NAMESPACE" --timeout=180s
    print_success "Deleted namespace '$NAMESPACE'"
}

display_summary() {
    print_section "Cleanup Complete!"
    echo ""
    if [ "$MODE" = "integration-only" ]; then
        print_success "Run:AI integration removed. Standalone authentik is still running."
    else
        print_success "Standalone authentik namespace removed"
        if [ "$SKIP_RUNAI" != true ]; then
            echo "  • Run:AI IDP, the seeded projects, and their access rules"
        fi
    fi
    echo ""
}

main() {
    case "$MODE" in
        --help|-h)
            usage
            exit 0
            ;;
        --integration-only)
            MODE="integration-only"
            ;;
        --all|"")
            MODE="all"
            ;;
        *)
            usage
            exit 1
            ;;
    esac

    print_section "Standalone authentik Cleanup"
    check_prerequisites
    NAMESPACE="${AUTHENTIK_NAMESPACE:-$DEFAULT_NAMESPACE}"
    if kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; then
        load_standalone_config
    fi

    confirm_cleanup
    load_runai_from_secret
    delete_runai_resources

    if [ "$MODE" = "integration-only" ]; then
        reset_integration_secret
    else
        delete_namespace
    fi
    display_summary
}

main
