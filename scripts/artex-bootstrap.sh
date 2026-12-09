#!/usr/bin/env bash
# =============================================================================
# artex-bootstrap.sh — make a fresh ARTEX install start with `nix run` alone.
#
# Does, once, idempotently:
#
#   1. create + start a local PostgreSQL owned by this user (initdb, no root,
#      no podman, no systemd unit) under $ARTEX_DATA_DIR/pgdata;
#   2. let ARTEX itself create the schema (it embeds db/schema.sql and runs the
#      migrations on every start) by starting it once and stopping it again;
#   3. set the single ARTEX login (username is fixed as `ARTEX`) through
#      scripts/reset-password.sh — the existing, already-audited code path that
#      hashes with pgcrypto bcrypt and bumps auth.password_version;
#   4. write config.json with the database, so the next `nix run` just works.
#
# It is safe to re-run: an existing cluster is reused, an already-set password is
# kept unless ARTEX_PASSWORD/ARTEX_PASSWORD_FILE says otherwise, and config.json
# is only written when there is no database configured yet.
#
# Password sources, in order:
#   ARTEX_PASSWORD_FILE   file holding the password (sops/age/secret mount)
#   ARTEX_PASSWORD        the password itself (e.g. from `pass`); argv is avoided
#   (neither)             a random 24-character password is generated and printed
#                         once, on stdout, so it ends up in your terminal and not
#                         in a log file
#
# Environment:
#   ARTEX_DATA_DIR        root of all runtime state (default below)
#   ARTEX_CONFIG          config.json to write (default: next to it)
#   ARTEX_PG_PORT         port for the private cluster (default 5433, loopback only)
#   ARTEX_BOOTSTRAP_FORCE 1 = reset the password even if one is already set
# =============================================================================
set -euo pipefail

die() { printf '\033[31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
info() { printf '\033[36m[*]\033[0m %s\n' "$*" >&2; }
ok() { printf '\033[32m[+]\033[0m %s\n' "$*" >&2; }

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
reset_script="$here/reset-password.sh"
[[ -x "$reset_script" ]] || die "reset-password.sh not found next to $0 ($reset_script)"

data_dir="${ARTEX_DATA_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/artex/data}"
pgdir="$data_dir/pgdata"
port="${ARTEX_PG_PORT:-5433}"
db_user="artex"
db_name="artex"
config_path="${ARTEX_CONFIG:-$(dirname "$data_dir")/config.json}"
# The key dir lives beside the data dir, not inside it: it holds jwt.key and
# secret.key, which must not be in the tree the agent's file tools can browse.
key_dir="${ARTEX_JWT_KEY_DIR:-$(dirname "$data_dir")/keys}"

mkdir -p "$data_dir" "$key_dir"
chmod 0700 "$key_dir" 2>/dev/null || true

# ---- Locate PostgreSQL ------------------------------------------------------
# pg_ctl/initdb/psql come from wherever Nix put them; ARTEX_PG_BINDIR lets the
# wrapper pin the exact package so the tools and the cluster always agree.
pgbin="${ARTEX_PG_BINDIR:-}"
if [[ -z "$pgbin" ]]; then
  for c in pg_ctl initdb psql; do
    command -v "$c" >/dev/null 2>&1 || die "PostgreSQL tool '$c' not found. Run this through 'nix run' (it provides them), or set ARTEX_PG_BINDIR."
  done
else
  for c in pg_ctl initdb psql; do
    [[ -x "$pgbin/$c" ]] || die "$pgbin/$c not found (ARTEX_PG_BINDIR is wrong)"
  done
fi
pg() { if [[ -n "$pgbin" ]]; then "$pgbin/$1" "${@:2}"; else "$1" "${@:2}"; fi; }

# ---- 1. Cluster -------------------------------------------------------------
# A private cluster on a loopback port: it must never collide with a system
# PostgreSQL, and it must not listen on the network at all.
if [[ ! -f "$pgdir/PG_VERSION" ]]; then
  info "creating a private PostgreSQL cluster in $pgdir"
  mkdir -p "$pgdir"
  chmod 0700 "$pgdir"
  pg initdb -D "$pgdir" -U "$db_user" --auth=trust --encoding=UTF8 --locale=C >/dev/null
  # trust on a loopback-only socket + loopback TCP is the same posture the Docker
  # image uses for inside-container connections. The cluster is not reachable
  # from the network, and ARTEX's own isolation self-test covers agent processes.
  cat >>"$pgdir/postgresql.conf" <<EOF
listen_addresses = '127.0.0.1'
port = $port
unix_socket_directories = '$pgdir'
fsync = on
EOF
  ok "cluster created"
fi

if ! pg pg_ctl -D "$pgdir" status >/dev/null 2>&1; then
  info "starting PostgreSQL on 127.0.0.1:$port"
  pg pg_ctl -D "$pgdir" -l "$data_dir/postgres.log" -w -t 60 start >/dev/null || {
    tail -20 "$data_dir/postgres.log" >&2 || true
    die "PostgreSQL did not start (log: $data_dir/postgres.log)"
  }
fi
ok "PostgreSQL running on 127.0.0.1:$port"

pg_psql() { pg psql -h 127.0.0.1 -p "$port" -U "$db_user" -d postgres -v ON_ERROR_STOP=1 -q "$@"; }

# The database itself (initdb only creates the template + postgres databases).
if [[ "$(pg_psql -tAc "SELECT 1 FROM pg_database WHERE datname='$db_name'")" != "1" ]]; then
  pg_psql -c "CREATE DATABASE \"$db_name\" OWNER \"$db_user\"" >/dev/null
  ok "database '$db_name' created"
fi

dsn="postgres://$db_user@127.0.0.1:$port/$db_name?sslmode=disable"

# ---- 2. Schema --------------------------------------------------------------
# ARTEX embeds schema.sql and applies the migrations on every start, so the
# schema is created by the binary itself. Starting it and stopping it is what
# makes the settings table exist for step 3.
needs_schema=0
if [[ "$(pg psql "$dsn" -tAc "SELECT to_regclass('public.settings') IS NOT NULL" 2>/dev/null || echo f)" != "t" ]]; then
  needs_schema=1
fi
if [[ "$needs_schema" -eq 1 ]]; then
  command -v artex >/dev/null 2>&1 || die "artex not on PATH; run bootstrap via 'nix run' so it is"
  info "letting artex create the schema (schema.sql + migrations)"
  # A throwaway data dir so the schema run cannot touch the real one, but NOT a
  # throwaway key dir: artex writes secret.key there and uses it for the secrets
  # it seeds during startup. Discarding it would leave the database holding
  # encrypted values with no key to read them, which the next real start refuses.
  schema_tmp=$(mktemp -d)
  ARTEX_ALLOW_UNISOLATED=1 ARTEX_PG_DSN="$dsn" ARTEX_JWT_KEY_DIR="$key_dir" \
    artex -addr 127.0.0.1:0 -proxy 127.0.0.1:0 \
    -data "$schema_tmp" -exec-uid -1 \
    >"$schema_tmp/artex.log" 2>&1 &
  schema_pid=$!
  for _ in $(seq 1 60); do
    if [[ "$(pg psql "$dsn" -tAc "SELECT to_regclass('public.settings') IS NOT NULL" 2>/dev/null || echo f)" == "t" ]]; then
      break
    fi
    kill -0 "$schema_pid" 2>/dev/null || break
    sleep 1
  done
  kill -TERM "$schema_pid" 2>/dev/null || true
  wait "$schema_pid" 2>/dev/null || true
  rm -rf "$schema_tmp"
  [[ "$(pg psql "$dsn" -tAc "SELECT to_regclass('public.settings') IS NOT NULL" 2>/dev/null || echo f)" == "t" ]] || {
    die "the settings table was never created; artex could not start (see the log above)"
  }
  ok "schema ready"
else
  ok "schema already present"
fi

# ---- 3. Password ------------------------------------------------------------
have_pw="$(pg psql "$dsn" -tAc "SELECT COALESCE(value,'') FROM settings WHERE key='auth.password_hash'" 2>/dev/null || true)"
generated=0

if [[ -n "$have_pw" && "${ARTEX_BOOTSTRAP_FORCE:-0}" != "1" && -z "${ARTEX_PASSWORD:-}${ARTEX_PASSWORD_FILE:-}" ]]; then
  ok "an ARTEX password is already set; leaving it (ARTEX_BOOTSTRAP_FORCE=1 to reset)"
else
  if [[ -n "${ARTEX_PASSWORD_FILE:-}" ]]; then
    [[ -r "$ARTEX_PASSWORD_FILE" ]] || die "ARTEX_PASSWORD_FILE=$ARTEX_PASSWORD_FILE is not readable"
    # Trailing newline from an editor or `sops -d` is not part of the password.
    password=$(tr -d '\r\n' <"$ARTEX_PASSWORD_FILE")
    [[ -n "$password" ]] || die "ARTEX_PASSWORD_FILE=$ARTEX_PASSWORD_FILE is empty"
  elif [[ -n "${ARTEX_PASSWORD:-}" ]]; then
    password="$ARTEX_PASSWORD"
  else
    # 24 chars from a 62-symbol alphabet. `head -c` closes the pipe and `tr`
    # dies of SIGPIPE, which `pipefail` would report as the script's own failure
    # (exit 141), so this one pipeline runs with pipefail off.
    set +o pipefail
    password=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24)
    set -o pipefail
    [[ -n "$password" ]] || die "could not generate a password; set ARTEX_PASSWORD_FILE instead"
    generated=1
  fi

  info "setting the ARTEX login password through reset-password.sh"
  # reset-password.sh has no environment-variable password on purpose: -p would
  # put it in argv, where `ps` shows it. Its reads are the new password and its
  # confirmation (both `read -s`), answered here on stdin; -y answers the
  # "reset in this database?" prompt. --dsn keeps the connection out of argv too,
  # and psql gets the password through \getenv inside the script.
  #
  # pipefail stays off for this one pipe: printf can finish before the script
  # closes stdin, and a SIGPIPE on the leftover writes is not a reset failure.
  # The status that matters is psql's exit code, which is the script's.
  set +o pipefail
  printf '%s\n%s\ny\n' "$password" "$password" \
    | "$reset_script" --dsn "$dsn" --config /nonexistent -y >/dev/null 2>&1
  pipe_rc=$?
  set -o pipefail
  (( pipe_rc == 0 )) || die "reset-password.sh failed (run it by hand with --dsn '$dsn' to see why)"
  ok "password set for username ARTEX"

  if [[ "$generated" -eq 1 ]]; then
    echo
    echo "  ┌────────────────────────────────────────────────────────────┐"
    echo "  │  ARTEX login: ARTEX                                         │"
    printf '  │  password:    %-44s │\n' "$password"
    echo "  │  Shown once. Change it with scripts/reset-password.sh.      │"
    echo "  └────────────────────────────────────────────────────────────┘"
    echo
  fi
fi

# ---- 4. config.json ---------------------------------------------------------
# Only when no database is configured: an operator-supplied config wins.
if [[ ! -f "$config_path" ]]; then
  umask 0077
  mkdir -p "$(dirname "$config_path")"
  cat >"$config_path" <<EOF
{
  "database": {
    "dsn": "$dsn"
  }
}
EOF
  ok "wrote $config_path"
else
  ok "$config_path already exists; leaving it"
fi

ok "bootstrap complete — ARTEX will use PostgreSQL at 127.0.0.1:$port"
