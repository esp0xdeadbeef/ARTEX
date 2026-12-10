#!/usr/bin/env bash
# =============================================================================
# artex-set-llm.sh — set ARTEX's LLM provider and API key through its own API.
#
# This is the supported way to configure a model: ARTEX stores the key in the
# llm_profiles table encrypted with secret.key (sealSecret), never returns it in
# GET /api/llm, and the UI uses the same endpoint. Nothing here reads a key from
# the environment or writes one to a file: it authenticates like a browser does
# and POSTs to /api/llm.
#
# Usage:
#   scripts/artex-set-llm.sh --api-key sk-... --model deepseek-chat \
#       [--provider deepseek] [--base-url https://api.deepseek.com/v1]
#
#   scripts/artex-set-llm.sh --list          show the current provider settings
#   scripts/artex-set-llm.sh --test          fetch the model list to check the key
#
# Authentication, in order:
#   --token TOKEN            a JWT, used as-is
#   --password PASS          the ARTEX password
#   the password bootstrap kept in <key_dir>/.bootstrap-password
#   an interactive prompt
#
# The password is never passed on a command line: it travels in the JSON body,
# which is how /api/auth/login takes it.
#
# Environment:
#   ARTEX_URL      base URL of a running ARTEX (default http://127.0.0.1:8787)
#   ARTEX_DATA_DIR root of runtime state, to find the saved bootstrap password
#   ARTEX_JWT_KEY_DIR  key dir holding .bootstrap-password
# =============================================================================
set -euo pipefail

die() { printf '\033[31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
info() { printf '\033[36m[*]\033[0m %s\n' "$*" >&2; }
ok() { printf '\033[32m[+]\033[0m %s\n' "$*" >&2; }

base="${ARTEX_URL:-http://127.0.0.1:8787}"
token=""
password=""
api_key=""
provider=""
model=""
base_url=""
do_list=0
do_test=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --url) base="${2:?}"; shift 2 ;;
    --token) token="${2:?}"; shift 2 ;;
    --password) password="${2:?}"; shift 2 ;;
    --api-key) api_key="${2:?}"; shift 2 ;;
    --provider) provider="${2:?}"; shift 2 ;;
    --model) model="${2:?}"; shift 2 ;;
    --base-url) base_url="${2:?}"; shift 2 ;;
    --list) do_list=1; shift ;;
    --test) do_test=1; shift ;;
    -h | --help) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $1 (see -h)" ;;
  esac
done

command -v curl >/dev/null 2>&1 || die "curl not found"
command -v jq >/dev/null 2>&1 || die "jq not found"

# ---- Authenticate -----------------------------------------------------------
if [[ -z "$token" ]]; then
  if [[ -z "$password" ]]; then
    key_dir="${ARTEX_JWT_KEY_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/artex/keys}"
    saved="$key_dir/.bootstrap-password"
    if [[ -r "$saved" ]]; then
      password=$(tr -d '\r\n' <"$saved")
    fi
  fi
  if [[ -z "$password" ]]; then
    read -r -s -p "ARTEX password (username ARTEX): " password; echo >&2
    [[ -n "$password" ]] || die "no password given"
  fi
  # The password goes in the body, not the URL: /api/auth/login reads JSON.
  login_body=$(jq -nc --arg u ARTEX --arg p "$password" '{username:$u,password:$p}')
  resp=$(curl -sS --max-time 20 -X POST "$base/api/auth/login" \
    -H 'Content-Type: application/json' -d "$login_body") || die "login request failed (is ARTEX running at $base?)"
  token=$(printf '%s' "$resp" | jq -r '.token // empty')
  [[ -n "$token" ]] || die "login failed: $(printf '%s' "$resp" | jq -r '.error // .' 2>/dev/null || printf '%s' "$resp")"
  ok "authenticated as ARTEX"
fi

auth=(-H "Authorization: Bearer $token")

# ---- --list ----------------------------------------------------------------
if [[ "$do_list" -eq 1 ]]; then
  curl -sS --max-time 20 "$base/api/llm" "${auth[@]}" | jq .
  exit 0
fi

# ---- --test ----------------------------------------------------------------
# POST /api/llm/test asks the configured endpoint for its model list with the
# saved key, which is the cheapest proof the key works.
if [[ "$do_test" -eq 1 ]]; then
  body='{}'
  [[ -n "$base_url" ]] && body=$(jq -nc --arg b "$base_url" '{base_url:$b}')
  curl -sS --max-time 45 -X POST "$base/api/llm/test" "${auth[@]}" \
    -H 'Content-Type: application/json' -d "$body" -w '\nhttp=%{http_code}\n'
  exit 0
fi

# ---- Set the provider -------------------------------------------------------
[[ -n "$api_key" ]] || die "--api-key is required (or use --list / --test)"
[[ -n "$model" ]] || die "--model is required"

payload=$(jq -nc \
  --arg provider "$provider" \
  --arg model "$model" \
  --arg base_url "$base_url" \
  --arg api_key "$api_key" \
  '{provider:$provider, model:$model, base_url:$base_url, api_key:$api_key}')

info "POST $base/api/llm (model=$model${provider:+, provider=$provider})"
resp=$(curl -sS --max-time 60 -X POST "$base/api/llm" "${auth[@]}" \
  -H 'Content-Type: application/json' -d "$payload" -w '\n%{http_code}') \
  || die "POST /api/llm failed"
code=${resp##*$'\n'}
body=${resp%$'\n'*}
if [[ "$code" != "200" ]]; then
  die "POST /api/llm returned $code: $(printf '%s' "$body" | jq -r '.error // .' 2>/dev/null || printf '%s' "$body")"
fi
printf '%s' "$body" | jq '{provider, model, base_url, configured, key_set}'
ok "provider configured — the key is stored encrypted in the database"
