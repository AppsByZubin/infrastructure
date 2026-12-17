#!/usr/bin/env bash
set -Eeuo pipefail

# Rotate the GitHub token Argo CD uses for the infrastructure repository, then
# hard-refresh every Argo CD application that reads from it and wait until they
# have synced the current commit.
#
# Usage (on the production VM):
#   ./update_argocd_repo_pat.sh                 # prompts for the token
#   GITHUB_PAT=... ./update_argocd_repo_pat.sh  # non-interactive
#
# Do not enable shell tracing here: this script handles credentials. The token
# is never passed as a command-line argument, so it does not appear in `ps`.

REPO_URL="${REPO_URL:-https://github.com/AppsByZubin/infrastructure.git}"
REPO_NAME="${REPO_NAME:-infrastructure}"
ARGO_REVISION="${ARGO_REVISION:-main}"
GITHUB_USERNAME="${GITHUB_USERNAME:-AppsByZubin}"
ARGOCD_NAMESPACE="${ARGOCD_NAMESPACE:-argocd}"
NAMESPACE="${NAMESPACE:-botspace}"
WAIT_SECONDS="${WAIT_SECONDS:-300}"
REPO_SERVER_RESTART_AFTER_SECONDS="${REPO_SERVER_RESTART_AFTER_SECONDS:-45}"

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '==> %s\n' "$*"
}

for command_name in curl jq kubectl; do
  command -v "${command_name}" >/dev/null 2>&1 || die "${command_name} is not installed"
done

normalize_url() {
  local url="${1,,}"
  url="${url%/}"
  url="${url%.git}"
  printf '%s' "${url}"
}

NORMALIZED_REPO_URL="$(normalize_url "${REPO_URL}")"
GITHUB_REPO="${NORMALIZED_REPO_URL#https://github.com/}"
[[ "${GITHUB_REPO}" =~ ^[a-z0-9._-]+/[a-z0-9._-]+$ ]] ||
  die "REPO_URL must look like https://github.com/<owner>/<repo>.git"

work_dir="$(mktemp -d)"
cleanup() {
  rm -rf "${work_dir}"
  unset GITHUB_PAT
}
trap cleanup EXIT

printf 'Kubernetes context: %s\n' "$(kubectl config current-context)"
printf 'Repository:         %s (%s)\n' "${REPO_URL}" "${ARGO_REVISION}"

# --- 1. Read and validate the new token ------------------------------------

if [[ -z "${GITHUB_PAT:-}" ]]; then
  read -rsp "New GitHub token for ${GITHUB_USERNAME}: " GITHUB_PAT
  printf '\n'
fi
[[ -n "${GITHUB_PAT}" ]] || die "no token provided"

# Sends the token in a header through curl's stdin config, never via argv.
github_api() {
  local path="$1" accept="$2"
  shift 2
  printf 'header = "Authorization: Bearer %s"\n' "${GITHUB_PAT}" |
    curl -sS -K - \
      -H "Accept: ${accept}" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      "$@" \
      "https://api.github.com${path}"
}

info "Validating the token against ${GITHUB_REPO}"
http_code="$(
  github_api "/repos/${GITHUB_REPO}" application/vnd.github+json \
    -D "${work_dir}/headers" -o "${work_dir}/body" -w '%{http_code}'
)" || die "could not reach api.github.com"

case "${http_code}" in
  200) ;;
  401) die "GitHub rejected the token (401): it is invalid, expired or revoked" ;;
  403 | 404) die "the token cannot read ${GITHUB_REPO} (${http_code}): grant it Contents: Read-only on this repository" ;;
  *) die "unexpected response from GitHub: HTTP ${http_code}" ;;
esac

token_expiry="$(
  grep -i '^github-authentication-token-expiration:' "${work_dir}/headers" |
    cut -d: -f2- | tr -d '\r' | sed 's/^ *//' || true
)"
printf 'Token is valid. Expires: %s\n' "${token_expiry:-never (or not reported)}"

expected_sha="$(
  github_api "/repos/${GITHUB_REPO}/commits/${ARGO_REVISION}" application/vnd.github.sha -f
)" || die "could not resolve ${ARGO_REVISION} in ${GITHUB_REPO}"
printf 'Current %s commit: %s\n' "${ARGO_REVISION}" "${expected_sha}"

# --- 2. Update the Argo CD credential secrets ------------------------------

patch_secret_credentials() {
  local secret_name="$1"
  PAT="${GITHUB_PAT}" USERNAME="${GITHUB_USERNAME}" \
    jq -n '{stringData: {username: env.USERNAME, password: env.PAT}}' |
    kubectl -n "${ARGOCD_NAMESPACE}" patch secret "${secret_name}" \
      --type merge --patch-file /dev/stdin >/dev/null
  printf '    updated secret %s\n' "${secret_name}"
}

# Repository secrets whose URL is exactly this repository.
mapfile -t repository_secrets < <(
  kubectl -n "${ARGOCD_NAMESPACE}" get secrets \
    -l argocd.argoproj.io/secret-type=repository -o json |
    jq -r --arg url "${NORMALIZED_REPO_URL}" '
      .items[]
      | select(((.data.url // "") | @base64d | ascii_downcase
                | sub("/$"; "") | sub("\\.git$"; "")) == $url)
      | .metadata.name'
)

# Credential templates whose URL prefix covers this repository.
mapfile -t credential_templates < <(
  kubectl -n "${ARGOCD_NAMESPACE}" get secrets \
    -l argocd.argoproj.io/secret-type=repo-creds -o json |
    jq -r --arg url "${NORMALIZED_REPO_URL}" '
      .items[]
      | ((.data.url // "") | @base64d | ascii_downcase | sub("/$"; "")) as $prefix
      | select($prefix != "" and ($url == $prefix or ($url | startswith($prefix + "/"))))
      | .metadata.name'
)

if ((${#repository_secrets[@]} == 0 && ${#credential_templates[@]} == 0)); then
  info "No Argo CD credentials found for ${REPO_URL}; creating repository secret repo-${REPO_NAME}"
  PAT="${GITHUB_PAT}" USERNAME="${GITHUB_USERNAME}" \
    jq -n \
      --arg name "repo-${REPO_NAME}" \
      --arg namespace "${ARGOCD_NAMESPACE}" \
      --arg url "${REPO_URL}" \
      --arg repo_name "${REPO_NAME}" '
      {
        apiVersion: "v1",
        kind: "Secret",
        metadata: {
          name: $name,
          namespace: $namespace,
          labels: {"argocd.argoproj.io/secret-type": "repository"}
        },
        type: "Opaque",
        stringData: {
          type: "git",
          name: $repo_name,
          url: $url,
          username: env.USERNAME,
          password: env.PAT
        }
      }' |
    kubectl apply -f - >/dev/null
  printf '    created secret repo-%s\n' "${REPO_NAME}"
else
  if ((${#repository_secrets[@]} > 0)); then
    info "Updating repository secrets for ${REPO_URL}"
    for secret_name in "${repository_secrets[@]}"; do
      patch_secret_credentials "${secret_name}"
    done
  fi
  if ((${#credential_templates[@]} > 0)); then
    info "Updating credential templates that cover ${REPO_URL}"
    for secret_name in "${credential_templates[@]}"; do
      patch_secret_credentials "${secret_name}"
    done
  fi
fi

# --- 3. Hard-refresh the applications that use this repository -------------

mapfile -t apps < <(
  kubectl -n "${ARGOCD_NAMESPACE}" get applications -o json |
    jq -r --arg url "${NORMALIZED_REPO_URL}" '
      .items[]
      | select(
          [.spec.source.repoURL?, (.spec.sources // [])[].repoURL]
          | map(select(. != null) | ascii_downcase | sub("/$"; "") | sub("\\.git$"; ""))
          | index($url)
        )
      | .metadata.name'
)
((${#apps[@]} > 0)) || die "no Argo CD applications use ${REPO_URL}"
printf 'Applications using this repository: %s\n' "${apps[*]}"

hard_refresh_apps() {
  local app
  for app in "${apps[@]}"; do
    kubectl -n "${ARGOCD_NAMESPACE}" annotate application "${app}" \
      argocd.argoproj.io/refresh=hard --overwrite >/dev/null
  done
}

info "Requesting a hard refresh"
hard_refresh_apps

# --- 4. Wait for every application to sync the current commit --------------

# Prints: sync status, synced revision, target revision, health, errors.
# Empty fields become "-" so tab-separated `read` keeps the columns aligned.
app_state() {
  kubectl -n "${ARGOCD_NAMESPACE}" get application "$1" -o json |
    jq -r '[
      (.status.sync.status // "-"),
      (.status.sync.revision // "-"),
      (.spec.source.targetRevision // .spec.sources[0].targetRevision // "-"),
      (.status.health.status // "-"),
      ((.status.conditions // [])
        | map(select(.type | endswith("Error")) | .message)
        | join("; ")
        | if . == "" then "-" else . end)
    ] | @tsv'
}

info "Waiting up to ${WAIT_SECONDS}s for applications to sync ${expected_sha:0:7}"
start_seconds="${SECONDS}"
deadline=$((SECONDS + WAIT_SECONDS))
repo_server_restarted=0
timed_out=0

while :; do
  pending=0
  auth_failing=0

  for app in "${apps[@]}"; do
    IFS=$'\t' read -r sync_status revision target_revision _health errors < <(app_state "${app}")

    if [[ "${errors}" != "-" ]]; then
      pending=1
      if [[ "${errors}" == *"authentication required"* || "${errors}" == *"Invalid username or token"* ]]; then
        auth_failing=1
      fi
      continue
    fi

    if [[ "${sync_status}" != "Synced" ]]; then
      pending=1
      continue
    fi

    if [[ "${target_revision}" == "${ARGO_REVISION}" && "${revision}" != "${expected_sha}" ]]; then
      pending=1
    fi
  done

  ((pending)) || break

  # The repo server can keep serving a cached authentication failure. Restart
  # it once if the old error outlives the refresh.
  if ((auth_failing && !repo_server_restarted &&
    SECONDS - start_seconds >= REPO_SERVER_RESTART_AFTER_SECONDS)); then
    info "Authentication error persists; restarting argocd-repo-server"
    kubectl -n "${ARGOCD_NAMESPACE}" rollout restart deploy/argocd-repo-server >/dev/null
    kubectl -n "${ARGOCD_NAMESPACE}" rollout status deploy/argocd-repo-server --timeout=180s
    hard_refresh_apps
    repo_server_restarted=1
  fi

  if ((SECONDS >= deadline)); then
    timed_out=1
    break
  fi
  sleep 5
done

# --- 5. Report -------------------------------------------------------------

printf '\n%-20s %-10s %-12s %-9s %s\n' APPLICATION SYNC HEALTH REVISION ERRORS
for app in "${apps[@]}"; do
  IFS=$'\t' read -r sync_status revision _target health errors < <(app_state "${app}")
  printf '%-20s %-10s %-12s %-9s %s\n' "${app}" "${sync_status}" "${health}" "${revision:0:7}" "${errors}"
done

printf '\nJobs in %s:\n' "${NAMESPACE}"
kubectl -n "${NAMESPACE}" get jobs \
  -o custom-columns='NAME:.metadata.name,CHART:.metadata.annotations.appsbyzubin\.com/restart-revision,IMAGE:.spec.template.spec.containers[0].image,ACTIVE:.status.active,SUCCEEDED:.status.succeeded,FAILED:.status.failed' ||
  true

if ((timed_out)); then
  die "timed out after ${WAIT_SECONDS}s; check the ERRORS column above"
fi

printf '\nAll applications synced %s.\n' "${expected_sha:0:7}"
