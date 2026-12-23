#!/bin/bash
# This file is identical on all maintained branches (main, 8.3, 8.2, 8.0, 7.0, 6.0).
set -euo pipefail

log() {
  echo "[entrypoint.sh] $*"
}

fail() {
  log "ERROR: $*"
  exit 1
}

# An empty value means the same as NONE
is_set() {
  [[ -n "${1:-}" && "${1}" != 'NONE' ]]
}

is_true() {
  case "${1,,}" in
    true | 1 | yes | on) return 0 ;;
    *) return 1 ;;
  esac
}

log "Starting entrypoint.sh"
log "Running with UID $(id -u) and GID $(id -g)"

if [[ $# -gt 0 && "$*" != 'mongod' && "$*" != '/usr/bin/mongod' ]]; then
  log "WARNING: container arguments are ignored, use MONGO_EXTRA_ARGS instead"
fi

# Exported because the mongosh scripts read them from the environment. Values
# never become part of a script or a command line, so every character is
# allowed and nothing shows up in the process list.
export MONGO_ROOT_USERNAME="${MONGO_ROOT_USERNAME:-root}"
export MONGO_ROOT_PWD="${MONGO_ROOT_PWD:-NONE}"
export MONGO_PORT

readonly MONGO_BOOTSTRAP_PORT="${MONGO_BOOTSTRAP_PORT:-$((MONGO_PORT + 1))}"
readonly BOOTSTRAP_LOG=/tmp/mongod-bootstrap.log
readonly REPLICA_KEY_FILE="${MONGO_DATA_DIR}/replica.key"

mongod_pid() {
  # pgrep exits 1 when nothing matches, which would abort the whole script via
  # `set -e` before the caller can react. Also never return more than one pid.
  # -x is required: mongosh renames itself to "mongosh mongodb://...", which a
  # plain `pgrep mongod` matches too - the container then exits with that client.
  pgrep -x mongod 2>/dev/null | head -n 1 || true
}

stop_mongod() {
  local pid
  pid=$(mongod_pid)
  if [[ -z "${pid}" ]]; then
    log "No mongod process found"
    return 0
  fi

  # SIGTERM is a clean shutdown (including step down of a primary) and needs
  # neither a login nor the port
  log "Stop MongoDb"
  kill -TERM "${pid}" 2>/dev/null || true
  while kill -0 "${pid}" 2>/dev/null; do
    sleep 0.2
  done
  log "MongoDB stopped"
}

handle_signal() {
  trap '' INT TERM HUP
  log "Received shutdown signal"
  stop_mongod
  exit 0
}

trap handle_signal INT TERM HUP

wait_for_mongod_shutdown() {
  local pid
  pid=$(mongod_pid)
  [[ -n "${pid}" ]] || fail "mongod is not running after startup"

  log "MongoDb running with PID ${pid}"
  while kill -0 "${pid}" 2>/dev/null; do
    # bash runs a trap only after a foreground command has finished, but
    # `wait` is interrupted immediately
    sleep 1 &
    wait $! || true
  done

  # mongod empties its lock file on a clean shutdown only
  if [[ -s "${MONGO_DATA_DIR}/mongod.lock" ]]; then
    fail "mongod process ${pid} died unexpectedly"
  fi
  log "mongod process ${pid} has exited"
}

setup_mongosh_home() {
  # Setup mongosh home to avoid permission issues when running as non-root user
  log "Setup mongosh home"
  local mongosh_runtime_home="/tmp/mongosh-home"

  rm -rf "${mongosh_runtime_home}"
  mkdir -p "${mongosh_runtime_home}/.config"

  export HOME="${mongosh_runtime_home}"
  export XDG_CONFIG_HOME="${mongosh_runtime_home}/.config"
}

check_data_dir() {
  local file hint
  hint="the container runs with UID $(id -u) and GID $(id -g). Data of an image that ran as root has to be handed over once, see 'Persistence' in the README"

  log "Create Mongo Data Dir <${MONGO_DATA_DIR}>"
  mkdir -p "${MONGO_DATA_DIR}" || fail "can not create ${MONGO_DATA_DIR}: ${hint}"
  [[ -w "${MONGO_DATA_DIR}" && -x "${MONGO_DATA_DIR}" ]] || fail "no write permission for ${MONGO_DATA_DIR}: ${hint}"

  for file in "${MONGO_DATA_DIR}"/{mongod.lock,storage.bson,WiredTiger,WiredTiger.wt,WiredTiger.turtle,journal}; do
    if [[ -e "${file}" && ! (-r "${file}" && -w "${file}") ]]; then
      fail "no read and write permission for ${file}: ${hint}"
    fi
  done
}

run_mongosh() {
  local port="$1"
  local script="$2"
  mongosh --quiet --norc --port "${port}" admin --eval "${script}"
}

start_bootstrap_mongod() {
  # Private instance: localhost only, own port, no authentication
  local args=(--port "${MONGO_BOOTSTRAP_PORT}" --bind_ip 127.0.0.1 --dbpath "${MONGO_DATA_DIR}")
  local arg

  # mongod refuses to start when these differ from the existing data files
  for arg in "${mongo_extra_args[@]}"; do
    case "${arg}" in
      --directoryperdb | --wiredTigerDirectoryForIndexes) args+=("${arg}") ;;
    esac
  done

  rm -f "${BOOTSTRAP_LOG}"
  if ! mongod "${args[@]}" --fork --logpath "${BOOTSTRAP_LOG}" 2>&1; then
    tail -n 50 "${BOOTSTRAP_LOG}" || true
    fail "MongoDb for upgrade Information did not start"
  fi
}

set_feature_compatibility_version() {
  local version confirm=", confirm: true"
  version=$(cat /mongoshort.txt)

  # confirm is mandatory since 7.0 and rejected as unknown field before
  if [[ ${version%%.*} -lt 7 ]]; then
    confirm=""
  fi

  log "Set Feature Compatibility Version to <${version}>"
  run_mongosh "${MONGO_BOOTSTRAP_PORT}" "db.adminCommand( { setFeatureCompatibilityVersion: '${version}'${confirm} } );"
  run_mongosh "${MONGO_BOOTSTRAP_PORT}" "db.adminCommand( { getParameter: 1, featureCompatibilityVersion: 1 } );"
}

# The password of the environment always wins. An existing user is updated and
# not recreated: it keeps its id and additional roles, and nothing is written
# when the password is already the right one. That matters for replica sets,
# because this instance writes past the oplog.
apply_root_user() {
  log "Apply root user and password from environment"
  # shellcheck disable=SC2016
  run_mongosh "${MONGO_BOOTSTRAP_PORT}" '
    const name = process.env.MONGO_ROOT_USERNAME;
    const pwd = process.env.MONGO_ROOT_PWD;
    const user = db.getUser(name);
    if (!user) {
      db.createUser({ user: name, pwd: pwd, roles: ["root"] });
      print("[entrypoint.sh] root user created");
    } else {
      if (!user.roles.some((r) => r.role === "root" && r.db === "admin")) {
        db.grantRolesToUser(name, ["root"]);
      }
      let valid = false;
      try { valid = db.auth(name, pwd).ok === 1; } catch (e) { valid = false; }
      if (!valid) {
        db.updateUser(name, { pwd: pwd });
        print("[entrypoint.sh] root password updated");
      }
    }
  '
}

prepare_replica_key() {
  if [[ ${MONGO_REPLICA_KEY:-RANDOM} != 'RANDOM' && ${MONGO_REPLICA_KEY:-} != '' ]]; then
    log "use given replica key"
    # the key of a previous start is read-only (400), so a non-root user can
    # only replace the file, not overwrite it
    rm -f "${REPLICA_KEY_FILE}"
    echo "${MONGO_REPLICA_KEY}" >"${REPLICA_KEY_FILE}"
  elif [[ -s "${REPLICA_KEY_FILE}" ]]; then
    log "use existing replica key"
  else
    log "generate random replica key"
    rm -f "${REPLICA_KEY_FILE}"
    openssl rand -base64 741 >"${REPLICA_KEY_FILE}"
  fi
  chmod 400 "${REPLICA_KEY_FILE}" || fail "no permission for ${REPLICA_KEY_FILE}"
}

# Runs against the final instance, so authentication is already active
init_replica_set() {
  log "Check and initiate ReplicaSet"
  # shellcheck disable=SC2016
  run_mongosh "${MONGO_PORT}" '
    const info = (m) => print("[entrypoint.sh] " + m);
    const pwd = process.env.MONGO_ROOT_PWD;
    if (pwd !== "" && pwd !== "NONE") {
      db.auth(process.env.MONGO_ROOT_USERNAME, pwd);
    }
    const self = os.hostname() + ":" + process.env.MONGO_PORT;
    let initiated = false;
    let done = false;
    for (let i = 0; i < 60 && !done; i++) {
      let status;
      try { status = db.adminCommand({ replSetGetStatus: 1 }); } catch (e) { status = { ok: 0, code: e.code }; }
      if (status.ok === 1) {
        // a new single member becomes primary right away, others may take their time
        done = !initiated || db.hello().isWritablePrimary;
      } else if (status.code === 94 && !initiated) {
        try {
          rs.initiate();
          initiated = true;
          info("ReplicaSet initiated");
        } catch (e) {
          if (e.code !== 23) { throw e; } // AlreadyInitialized: config is still loading
        }
      } else if (status.code === 93) {
        const config = db.adminCommand({ replSetGetConfig: 1 }).config;
        const host = config.members[0].host;
        // rs.initiate() stores the container id as host, which changes with every new container
        if (config.members.length === 1 && /^[0-9a-f]{12}:\d+$/.test(host) && !initiated) {
          config.members[0].host = self;
          config.version++;
          rs.reconfig(config, { force: true });
          initiated = true;
          info("ReplicaSet member renamed from " + host + " to " + self);
        } else if (!initiated) {
          info("WARNING: " + self + " is not a member of the ReplicaSet (" + config.members.map((m) => m.host).join(", ") + "). Use a fixed hostname for this container or run rs.reconfig()");
          done = true;
        }
      }
      if (!done) { sleep(500); }
    }
    if (!done) { throw new Error("ReplicaSet is not ready"); }
  '
}

declare -a mongo_extra_args=()

if [[ -n "${MONGO_EXTRA_ARGS:-}" ]]; then
  read -r -a mongo_extra_args <<<"${MONGO_EXTRA_ARGS}"
fi

check_data_dir
setup_mongosh_home

if is_set "${MONGO_WIREDTIGER_CACHE_SIZE_GB:-}"; then
  log "Set wiredTigerCacheSizeGB to <${MONGO_WIREDTIGER_CACHE_SIZE_GB}>"
  mongo_extra_args+=(--wiredTigerCacheSizeGB "${MONGO_WIREDTIGER_CACHE_SIZE_GB}")
fi

if is_set "${MONGO_STORAGEENGINE:-}"; then
  log "Set StorageEngine to <${MONGO_STORAGEENGINE}>"
  mongo_extra_args+=(--storageEngine "${MONGO_STORAGEENGINE}")
fi

if is_set "${MONGO_BINDING:-}"; then
  log "Set IpBinding to <${MONGO_BINDING}>"
  read -r -a binding_args <<<"${MONGO_BINDING}"
  mongo_extra_args+=("${binding_args[@]}")
fi

if is_set "${MONGO_MAX_CONNECTIONS:-}"; then
  log "Set Max Connections to <${MONGO_MAX_CONNECTIONS}>"
  mongo_extra_args+=(--maxConns "${MONGO_MAX_CONNECTIONS}")
fi

log "Upgrade MongoDb stored files if needed"
mongod --port "${MONGO_BOOTSTRAP_PORT}" --upgrade --dbpath "${MONGO_DATA_DIR}" "${mongo_extra_args[@]}"

log "Starting MongoDb for upgrade Information"
start_bootstrap_mongod

if is_set "${MONGO_REPLICA_SET_NAME:-}"; then
  log "Skip Feature Compatibility Version set as Replica Set is used."
  log "INFO: Please set FCV manually on the Primary node after all members are upgraded."
else
  set_feature_compatibility_version
fi

if is_set "${MONGO_ROOT_PWD}"; then
  apply_root_user
fi

if [[ ${MONGO_REPLICA_SET_NAME:-} == 'Standalone0' ]]; then
  log "remove replicaSet definition for 'Standalone0' replicaSet"
  run_mongosh "${MONGO_BOOTSTRAP_PORT}" "db.getSiblingDB('local').dropDatabase();"
fi

stop_mongod

if is_set "${MONGO_REPLICA_SET_NAME:-}"; then
  log "use ReplicaSet definition"
  mongo_extra_args+=(--replSet "${MONGO_REPLICA_SET_NAME}")

  # The default of 15s is longer than the 10s `docker stop` waits before SIGKILL
  if [[ "${MONGO_EXTRA_ARGS:-}" != *shutdownTimeoutMillisForSignaledShutdown* ]]; then
    mongo_extra_args+=(--setParameter shutdownTimeoutMillisForSignaledShutdown=4000)
  fi
fi

if is_set "${MONGO_ROOT_PWD}"; then
  if is_set "${MONGO_REPLICA_SET_NAME:-}"; then
    prepare_replica_key
    mongo_extra_args+=(--keyFile "${REPLICA_KEY_FILE}")
  fi
  mongo_extra_args+=(--auth)
fi

mongo_log_file=""
if [[ ${MONGO_LOG:-NONE} == 'stdout' || ${MONGO_LOG:-NONE} == 'STDOUT' ]]; then
  log "set logpath to stdout"
  mongo_extra_args+=(--logpath "/proc/$$/fd/1")
  chown --dereference mongodb "/proc/$$/fd/1" "/proc/$$/fd/2" || :
elif is_set "${MONGO_LOG:-}"; then
  log "set logpath to ${MONGO_LOG}"
  mongo_log_file="${MONGO_LOG}"
  mongo_extra_args+=(--logpath "${MONGO_LOG}")
else
  mongo_extra_args+=(--syslog)
fi

log "Starting mongod..."
printf '[entrypoint.sh] Arguments on mongod startup'
printf ' %q' "${mongo_extra_args[@]}"
printf '\n'
if ! mongod --port "${MONGO_PORT}" --dbpath "${MONGO_DATA_DIR}" "${mongo_extra_args[@]}" --fork 2>&1; then
  if [[ -n "${mongo_log_file}" ]]; then
    tail -n 50 "${mongo_log_file}" || true
  fi
  fail "mongod did not start"
fi

if [[ -n "${mongo_log_file}" ]]; then
  log "Start following the mongodb log"
  tail -n +1 -F "${mongo_log_file}" &
fi

if is_set "${MONGO_REPLICA_SET_NAME:-}"; then
  if is_true "${MONGO_REPLICA_SKIP_INIT:-false}"; then
    log "Skip ReplicaSet initialization as requested"
  elif ! init_replica_set; then
    stop_mongod
    fail "ReplicaSet could not be initialized"
  fi
fi

wait_for_mongod_shutdown
