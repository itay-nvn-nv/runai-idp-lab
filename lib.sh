#!/bin/bash
# Shared helpers for deploy / integrate / cleanup.
# shellcheck disable=SC2034

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

PLACEHOLDER_RUNAI_CTRL_PLANE_URL="${PLACEHOLDER_RUNAI_CTRL_PLANE_URL:-https://runai-ctrl-plane.placeholder.invalid}"
DEFAULT_NAMESPACE="${AUTHENTIK_NAMESPACE:-authentik}"
DEFAULT_ADMIN_EMAIL="${AUTHENTIK_ADMIN_EMAIL:-admin@acme.zzz}"
DEFAULT_RUNAI_ADMIN_USERNAME="test@run.ai"
DEFAULT_RUNAI_ADMIN_PASSWORD="Abcd!234"
# Both providers are seeded; this picks which one is attached to the tenant.
DEFAULT_RUNAI_IDP_TYPE="OIDC"
JOB_IMAGE="${JOB_IMAGE:-wbitt/network-multitool}"
HELM_RELEASE="${AUTHENTIK_HELM_RELEASE:-authentik}"
AUTHENTIK_CHART="${AUTHENTIK_CHART:-authentik}"
AUTHENTIK_CHART_REPO="${AUTHENTIK_CHART_REPO:-https://charts.goauthentik.io}"
AUTHENTIK_CHART_VERSION="${AUTHENTIK_CHART_VERSION:-2026.8.6}"

# authentik object names the scripts create and look up again on re-runs.
OIDC_APP_SLUG="${OIDC_APP_SLUG:-runai-oidc}"
SAML_APP_SLUG="${SAML_APP_SLUG:-runai-saml}"
OIDC_CLIENT_ID="${OIDC_CLIENT_ID:-lab-oidc-client}"
RUNAI_SCOPE_NAME="${RUNAI_SCOPE_NAME:-runai}"

# EXPOSE_MODE=gateway attaches an HTTPRoute to an existing Gateway API gateway
# instead of creating an Ingress. Needed where the only trusted certificate is
# on the control-plane hostname, so authentik has to live under a path on it.
GATEWAY_NAME="${GATEWAY_NAME:-}"
GATEWAY_NAMESPACE="${GATEWAY_NAMESPACE:-}"
AUTHENTIK_URL_PATH="${AUTHENTIK_URL_PATH:-}"

print_info() {
    echo -e "${BLUE}[INFO]${NC} $1"
}

print_success() {
    echo -e "${GREEN}[SUCCESS]${NC} $1"
}

print_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

print_warning() {
    echo -e "${YELLOW}[WARNING]${NC} $1"
}

print_section() {
    echo ""
    echo -e "${BLUE}========================================${NC}"
    echo -e "${BLUE}$1${NC}"
    echo -e "${BLUE}========================================${NC}"
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# The roster is too long to print in full, so summarise it from realm.json and
# name one login per persona for whoever is about to demo the thing.
print_seeded_directory() {
    local seed="$SCRIPT_DIR/realm.json"
    if [ ! -f "$seed" ]; then
        return 0
    fi

    local users teams entitlements
    users=$(jq -r '.users | length' "$seed")
    teams=$(jq -r '[.groups[] | select(.attributes.kind == "team")] | length' "$seed")
    entitlements=$(jq -r '[.groups[] | select(.attributes.kind == "entitlement")] | length' "$seed")

    print_info "Seeded directory (every password is 123456):"
    echo "  • $users users across $teams org groups and $entitlements Run:AI entitlement groups"
    echo "  • Tenant admin:    gregory.patel@acme.zzz   (it-infrastructure + runai-admins)"
    echo "  • Dept admin:      maya.rosen@acme.zzz      (research-llm + runai-department-admins)"
    echo "  • Researcher:      wei.chen@acme.zzz        (research-llm + runai-researchers)"
    echo "  • Viewer:          rachel.adler@acme.zzz    (finance-ops + runai-viewers)"
    echo "  • Service account: svc-training-pipeline@acme.zzz"
    echo "  • Full roster in realm.json; pedro.alvarez is seeded deactivated on purpose"
}

check_prerequisites() {
    local extra_cmds=("$@")
    print_section "Checking Prerequisites"

    local missing_commands=()
    local cmd
    for cmd in kubectl jq "${extra_cmds[@]}"; do
        if ! command_exists "$cmd"; then
            missing_commands+=("$cmd")
        fi
    done

    if [ ${#missing_commands[@]} -ne 0 ]; then
        print_error "Missing required commands: ${missing_commands[*]}"
        print_info "Please install the missing commands and try again."
        exit 1
    fi

    if ! kubectl cluster-info >/dev/null 2>&1; then
        print_error "kubectl cannot reach a cluster. Check your kubeconfig / context."
        exit 1
    fi

    print_success "All prerequisites are met"
    print_info "Kube context: $(kubectl config current-context 2>/dev/null || echo unknown)"
}

render() {
    local src="$1"
    sed \
        -e "s|__NAMESPACE__|${NAMESPACE}|g" \
        -e "s|__HOSTNAME__|${AUTHENTIK_HOSTNAME}|g" \
        -e "s|__PUBLIC_URL__|${PUBLIC_URL}|g" \
        -e "s|__INTERNAL_URL__|${INTERNAL_URL}|g" \
        -e "s|__JOB_IMAGE__|${JOB_IMAGE}|g" \
        -e "s|__TLS_SECRET__|${TLS_SECRET_NAME}|g" \
        -e "s|__URL_PATH__|${URL_PATH:-/}|g" \
        -e "s|__SERVICE_NAME__|${HELM_RELEASE}-server|g" \
        -e "s|__GATEWAY_NAME__|${GATEWAY_NAME}|g" \
        -e "s|__GATEWAY_NAMESPACE__|${GATEWAY_NAMESPACE}|g" \
        "$src"
}

apply_rendered() {
    local src="$1"
    render "$src" | kubectl apply -f -
}

resource_exists() {
    local kind="$1"
    local name="$2"
    kubectl -n "$NAMESPACE" get "$kind" "$name" >/dev/null 2>&1
}

delete_if_exists() {
    local kind="$1"
    local name="$2"
    if resource_exists "$kind" "$name"; then
        kubectl -n "$NAMESPACE" delete "$kind" "$name" --timeout=60s
    fi
}

get_secret_value() {
    local secret_name="$1"
    local key="$2"
    kubectl -n "$NAMESPACE" get secret "$secret_name" -o jsonpath="{.data.$key}" 2>/dev/null | base64 -d
}

get_configmap_value() {
    local cm_name="$1"
    local key="$2"
    kubectl -n "$NAMESPACE" get configmap "$cm_name" -o jsonpath="{.data.$key}" 2>/dev/null
}

random_secret() {
    local bytes="${1:-32}"
    head -c "$((bytes * 2))" /dev/urandom | od -An -tx1 | tr -d ' \n' | cut -c "1-$((bytes * 2))"
}

wait_for_authentik() {
    local timeout="${1:-360s}"
    print_info "Waiting for authentik server to become ready..."
    if kubectl -n "$NAMESPACE" wait --for=condition=ready pod \
        -l "app.kubernetes.io/name=authentik,app.kubernetes.io/component=server" \
        --timeout="$timeout"; then
        print_success "authentik server is ready"
        return 0
    fi
    print_warning "authentik pod wait timed out; check: kubectl -n $NAMESPACE get pods"
    kubectl -n "$NAMESPACE" get pods -l "app.kubernetes.io/instance=${HELM_RELEASE}" || true
    return 1
}

authentik_is_installed() {
    if command_exists helm && helm status "$HELM_RELEASE" -n "$NAMESPACE" >/dev/null 2>&1; then
        return 0
    fi
    kubectl -n "$NAMESPACE" get pods -l app.kubernetes.io/name=authentik --no-headers 2>/dev/null | grep -q .
}

get_job_pod() {
    local job_name="$1"
    kubectl -n "$NAMESPACE" get pods -l "job-name=$job_name" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null
}

stream_container_logs() {
    local pod_name="$1"
    local container="$2"
    local is_init="$3"
    local timeout=300
    local elapsed=0

    print_info "Waiting for container '$container' to start..."

    while [ $elapsed -lt $timeout ]; do
        local state=""
        if [ "$is_init" = "true" ]; then
            state=$(kubectl -n "$NAMESPACE" get pod "$pod_name" -o jsonpath="{.status.initContainerStatuses[?(@.name==\"$container\")].state}" 2>/dev/null)
        else
            state=$(kubectl -n "$NAMESPACE" get pod "$pod_name" -o jsonpath="{.status.containerStatuses[?(@.name==\"$container\")].state}" 2>/dev/null)
        fi

        if echo "$state" | grep -q "running\|terminated"; then
            break
        fi

        sleep 2
        elapsed=$((elapsed + 2))
    done

    if [ $elapsed -ge $timeout ]; then
        print_error "Container '$container' did not start within $timeout seconds"
        exit 1
    fi

    echo ""
    echo -e "${YELLOW}--- [$container] logs ---${NC}"
    kubectl -n "$NAMESPACE" logs "$pod_name" -c "$container" -f 2>/dev/null || true
    echo -e "${YELLOW}--- [$container] end ---${NC}"
    echo ""

    local exit_code=""
    if [ "$is_init" = "true" ]; then
        exit_code=$(kubectl -n "$NAMESPACE" get pod "$pod_name" -o jsonpath="{.status.initContainerStatuses[?(@.name==\"$container\")].state.terminated.exitCode}" 2>/dev/null)
    else
        exit_code=$(kubectl -n "$NAMESPACE" get pod "$pod_name" -o jsonpath="{.status.containerStatuses[?(@.name==\"$container\")].state.terminated.exitCode}" 2>/dev/null)
    fi

    if [ "$exit_code" = "0" ]; then
        print_success "Container '$container' completed successfully"
    elif [ -n "$exit_code" ]; then
        print_error "Container '$container' failed with exit code $exit_code"
        exit 1
    fi
}

monitor_job() {
    local job_name="$1"
    local init_containers="$2"

    print_section "Monitoring Job '$job_name'"

    print_info "Waiting for job pod to be created..."
    local max_wait=120
    local waited=0
    local pod_name=""

    while [ $waited -lt $max_wait ]; do
        pod_name=$(get_job_pod "$job_name")
        if [ -n "$pod_name" ]; then
            break
        fi
        sleep 2
        waited=$((waited + 2))
    done

    if [ -z "$pod_name" ]; then
        print_error "Job pod was not created within $max_wait seconds"
        kubectl -n "$NAMESPACE" get job "$job_name" || true
        exit 1
    fi

    print_success "Job pod created: $pod_name"
    echo ""

    local container
    for container in $init_containers; do
        stream_container_logs "$pod_name" "$container" "true"
    done

    stream_container_logs "$pod_name" "main-container" "false"

    local job_status
    local job_failed
    job_status=$(kubectl -n "$NAMESPACE" get job "$job_name" -o jsonpath='{.status.conditions[?(@.type=="Complete")].status}' 2>/dev/null)
    job_failed=$(kubectl -n "$NAMESPACE" get job "$job_name" -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}' 2>/dev/null)

    if [ "$job_status" == "True" ]; then
        print_success "Job completed successfully!"
    elif [ "$job_failed" == "True" ]; then
        print_error "Job failed!"
        exit 1
    else
        print_warning "Job finished but status is unclear. Check manually:"
        print_info "kubectl -n $NAMESPACE get job $job_name"
    fi
}

strip_host() {
    local raw="$1"
    raw="${raw#https://}"
    raw="${raw#http://}"
    raw="${raw%%/*}"
    echo "$raw"
}

detect_gateways() {
    kubectl get gateways.gateway.networking.k8s.io -A -o json 2>/dev/null \
        | jq -r '.items[]? | "\(.metadata.namespace)/\(.metadata.name)"'
}

# An HTTPRoute lives in the authentik namespace, so the gateway only accepts it
# when a listener opts in to routes from elsewhere.
gateway_allows_other_namespaces() {
    kubectl -n "$1" get gateway "$2" -o json 2>/dev/null \
        | jq -e '[.spec.listeners[]?
                  | (.allowedRoutes.namespaces.from // "Same")
                  | select(. == "All" or . == "Selector")]
                 | length > 0' >/dev/null 2>&1
}

# Works out how traffic reaches this cluster. Prints ingress, gateway, both or
# none. An IngressClass with no controller behind it would read as a working
# ingress, so a cluster that has a gateway and no class at all is the clearest
# signal that Gateway API is the real entry point.
detect_expose_mode() {
    local classes gateways
    classes=$(kubectl get ingressclass -o name 2>/dev/null | grep -c . || true)
    gateways=$(detect_gateways | grep -c . || true)

    if [ "$classes" -gt 0 ] && [ "$gateways" -gt 0 ]; then
        echo "both"
    elif [ "$gateways" -gt 0 ]; then
        echo "gateway"
    elif [ "$classes" -gt 0 ]; then
        echo "ingress"
    else
        echo "none"
    fi
}

# A self-hosted Run:AI puts its control plane behind one ingress in
# runai-backend. On an env-in-a-click the authentik cluster *is* that cluster,
# so the control-plane URL, the hostname to sit beside, and the certificate to
# reuse are all readable from here instead of being asked for. Wildcard hosts
# are skipped: the backend ingress carries the real one.
detect_runai_ctrl_plane_host() {
    kubectl -n "${RUNAI_BACKEND_NAMESPACE:-runai-backend}" get ingress -o json 2>/dev/null \
        | jq -r '[.items[]?.spec.rules[]?.host // empty
                  | select(startswith("*") | not)]
                 | first // empty'
}

# Finds a certificate the cluster already serves for this hostname, exactly or
# through a wildcard. Reusing it is what makes a co-located deploy work on the
# first run: a self-signed certificate deploys just as cleanly and then fails
# at OIDC discovery, because the control plane has no reason to trust it.
detect_tls_secret_for_host() {
    local host="$1"
    kubectl get ingress -A -o json 2>/dev/null \
        | jq -r --arg h "$host" --arg w "*.${host#*.}" '
            [.items[]?
             | .metadata.namespace as $ns
             | .spec.tls[]?
             | select([.hosts[]?] | any(. == $h or . == $w))
             | "\($ns)/\(.secretName)"]
            | first // empty'
}

has_default_storage_class() {
    kubectl get storageclass -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep -q .
}

detect_ingress_class() {
    local named
    named=$(kubectl get ingressclass -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
    if [ -z "$named" ]; then
        return 1
    fi
    local default_class
    default_class=$(kubectl get ingressclass -o jsonpath='{range .items[?(@.metadata.annotations.ingressclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' 2>/dev/null | head -n1)
    if [ -n "$default_class" ]; then
        echo "$default_class"
        return 0
    fi
    echo "$named" | head -n1
}

is_placeholder_url() {
    local url="$1"
    [ -z "$url" ] || [[ "$url" == *placeholder.invalid* ]] || [ "$url" = "placeholder" ]
}

load_standalone_config() {
    NAMESPACE="${AUTHENTIK_NAMESPACE:-$DEFAULT_NAMESPACE}"
    if resource_exists configmap authentik-idp-config; then
        local stored_ns
        stored_ns=$(get_configmap_value authentik-idp-config NAMESPACE)
        if [ -z "$AUTHENTIK_NAMESPACE" ] && [ -n "$stored_ns" ]; then
            NAMESPACE="$stored_ns"
        fi
        AUTHENTIK_HOSTNAME="${AUTHENTIK_HOSTNAME:-$(get_configmap_value authentik-idp-config AUTHENTIK_HOSTNAME)}"
        PUBLIC_URL="${PUBLIC_URL:-$(get_configmap_value authentik-idp-config AUTHENTIK_PUBLIC_URL)}"
        INTERNAL_URL="${INTERNAL_URL:-$(get_configmap_value authentik-idp-config AUTHENTIK_INTERNAL_URL)}"
        TLS_SECRET_NAME="${AUTHENTIK_TLS_SECRET:-$(get_configmap_value authentik-idp-config TLS_SECRET_NAME)}"
        HELM_RELEASE="${AUTHENTIK_HELM_RELEASE:-$(get_configmap_value authentik-idp-config HELM_RELEASE)}"
        HELM_RELEASE="${HELM_RELEASE:-authentik}"
        EXPOSE_MODE="${EXPOSE_MODE:-$(get_configmap_value authentik-idp-config EXPOSE_MODE)}"
        URL_PATH="${URL_PATH:-$(get_configmap_value authentik-idp-config URL_PATH)}"
        GATEWAY_NAME="${GATEWAY_NAME:-$(get_configmap_value authentik-idp-config GATEWAY_NAME)}"
        GATEWAY_NAMESPACE="${GATEWAY_NAMESPACE:-$(get_configmap_value authentik-idp-config GATEWAY_NAMESPACE)}"
    fi
}
