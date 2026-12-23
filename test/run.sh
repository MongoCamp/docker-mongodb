#!/bin/bash
# Behaviour tests for the image. Needs only docker, no ports are published.
#
#   test/run.sh <image>              run all cases
#   test/run.sh <image> stop crash   run single cases
#
# JOBS=4                  number of cases running at the same time
# ENTRYPOINT=./file.sh    mount another entrypoint.sh over the one of the image
#
# This file is identical on all maintained branches (main, 8.3, 8.2, 8.0, 7.0, 6.0).
set -euo pipefail

CASES="standalone client_during_start crash clean_shutdown stop_during_start logfile
password_special_chars password_env_wins empty_values custom_port extra_args workdir
foreign_data_files replica_set replica_set_new_hostname replica_set_password_change
replica_set_no_unauthenticated_access replica_set_two_members replica_set_skip_init"

if [[ "${1:-}" != '--case' ]]; then
  image="${1:?usage: test/run.sh <image> [case...]}"
  shift
  docker image inspect "${image}" >/dev/null
  RUN_ID="mctest-$$"
  export RUN_ID
  # shellcheck disable=SC2048,SC2086
  if printf '%s\n' ${*:-$CASES} | xargs -P "${JOBS:-4}" -I{} "$0" --case {} "${image}"; then
    echo "all cases passed for ${image}"
    exit 0
  fi
  echo "FAILED for ${image}"
  exit 1
fi

# ---------------------------------------------------------------- single case
CASE="$2"
IMAGE="$3"
PREFIX="${RUN_ID}-${CASE//_/-}"
C="${PREFIX}_1"
OUT=$(mktemp)

cleanup() {
  local code=$?
  if [[ ${code} -eq 0 ]]; then
    echo "ok    ${CASE} (${SECONDS}s)"
  else
    echo "FAIL  ${CASE} (${SECONDS}s)"
    sed 's/^/      /' "${OUT}"
    for c in $(docker ps -aq --filter "name=^${PREFIX}_"); do
      echo "      --- $(docker inspect -f '{{.Name}} {{.State.Status}} exit={{.State.ExitCode}}' "${c}")"
      docker logs "${c}" 2>&1 | grep -v '"s":"I"' | tail -n 40 | sed 's/^/      /'
    done
  fi
  {
    docker ps -aq --filter "name=^${PREFIX}_" | xargs docker rm -fv
    docker volume ls -q --filter "name=^${PREFIX}_" | xargs docker volume rm
    docker network ls -q --filter "name=^${PREFIX}_" | xargs docker network rm
  } >/dev/null 2>&1 || true
  rm -f "${OUT}"
}
trap cleanup EXIT

die() {
  echo "$*" >>"${OUT}"
  exit 1
}

equals() { # <expected> <actual> <what>
  [[ "$1" == "$2" ]] || die "$3: expected <$1>, got <$2>"
}

start() { # <container> [docker run options...]
  local name="$1"
  shift
  local mount=()
  if [[ -n "${ENTRYPOINT:-}" ]]; then
    mount=(-v "$(cd "$(dirname "${ENTRYPOINT}")" && pwd)/$(basename "${ENTRYPOINT}"):/sbin/entrypoint.sh:ro")
  fi
  docker run -d --name "${name}" ${mount[@]+"${mount[@]}"} "$@" "${IMAGE}" >/dev/null 2>>"${OUT}" || die "docker run failed"
}

state() { docker inspect -f '{{.State.Status}}/{{.State.ExitCode}}' "$1"; }

wait_log() { # <container> <text> [how often]
  local i
  for ((i = 0; i < 300; i++)); do
    [[ $(docker logs "$1" 2>&1 | grep -cF -- "$2") -ge ${3:-1} ]] && return 0
    [[ $(state "$1") == running/* ]] || die "$1 stopped while waiting for <$2>: $(state "$1")"
    sleep 0.2
  done
  die "$1: <$2> not found in log within 60s"
}

wait_ready() { wait_log "$1" 'MongoDb running with PID' "${2:-1}"; }

wait_exit() { # <container> <seconds>
  local i
  for ((i = 0; i < $2 * 5; i++)); do
    [[ $(state "$1") == exited/* ]] && return 0
    sleep 0.2
  done
  die "$1 is still $(state "$1") after $2s"
}

js() { # <container> <script> [mongosh options...]
  local name="$1" script="$2"
  shift 2
  docker exec -e HOME=/tmp "${name}" mongosh --quiet --norc admin "$@" --eval "${script}" 2>>"${OUT}" | tail -n 1
}

stop_clean() { # docker stop within the default grace period, without SIGKILL
  docker stop -t 10 "$1" >/dev/null
  equals 'exited/0' "$(state "$1")" 'state after docker stop'
}

remembered_pid() { docker logs "$1" 2>&1 | sed -n 's/.*MongoDb running with PID \([0-9]*\).*/\1/p' | tail -n 1; }

INSERT='db.getSiblingDB("t").c.insertOne({a: 1}).acknowledged'
COUNT='db.getSiblingDB("t").c.countDocuments()'
AUTH=(-u root -p secret)
RS=(-e MONGO_REPLICA_SET_NAME=rs0 -e MONGO_ROOT_PWD=secret)

case_standalone() {
  start "$C"
  wait_ready "$C"
  equals true "$(js "$C" "${INSERT}")" insert
  equals "$(cut -d. -f1,2 <<<"$(js "$C" 'db.version()')")" \
    "$(js "$C" 'db.adminCommand({getParameter: 1, featureCompatibilityVersion: 1}).featureCompatibilityVersion.version')" 'feature compatibility version'
  stop_clean "$C"
  docker start "$C" >/dev/null
  wait_ready "$C" 2
  equals 1 "$(js "$C" "${COUNT}")" 'documents after restart'
  if docker logs "$C" 2>&1 | grep -q 'unclean shutdown'; then die 'unclean shutdown detected'; fi
}

# mongosh is called "mongosh mongodb://..." in the process list. A client that
# runs while the container starts must not be taken for the server.
case_client_during_start() {
  start "$C"
  wait_log "$C" 'Starting MongoDb for upgrade'
  docker exec -d "$C" mongosh 'mongodb://10.255.255.1/?serverSelectionTimeoutMS=8000&connectTimeoutMS=8000'
  wait_ready "$C"
  equals "$(docker exec "$C" pgrep -x mongod)" "$(remembered_pid "$C")" 'remembered PID'
  sleep 10
  equals 'running/0' "$(state "$C")" 'state after the client has finished'
}

case_crash() {
  start "$C"
  wait_ready "$C"
  docker exec "$C" pkill -9 -x mongod
  wait_exit "$C" 5
  equals 'exited/1' "$(state "$C")" 'state after a crash'
  docker start "$C" >/dev/null
  wait_ready "$C" 2
}

case_clean_shutdown() {
  start "$C"
  wait_ready "$C"
  js "$C" 'db.shutdownServer()' >/dev/null || true
  wait_exit "$C" 5
  equals 'exited/0' "$(state "$C")" 'state after db.shutdownServer()'
}

case_stop_during_start() {
  local delay n=1
  for delay in 0.3 0.8 1.3 1.8 2.5; do
    start "${PREFIX}_${n}"
    sleep "${delay}"
    stop_clean "${PREFIX}_${n}"
    n=$((n + 1))
  done
}

case_logfile() {
  start "$C" -e MONGO_LOG=/tmp/mongod.log
  wait_ready "$C"
  wait_log "$C" 'Waiting for connections'
  stop_clean "$C"
  docker start "$C" >/dev/null
  wait_ready "$C" 2
  docker exec "$C" pkill -9 -x mongod
  wait_exit "$C" 5
  equals 'exited/1' "$(state "$C")" 'state after a crash'
}

case_password_special_chars() {
  local pwd="-it's a\\d\"\$x y');print(1)//" user="o'neil"
  start "$C" -e MONGO_ROOT_USERNAME="${user}" -e MONGO_ROOT_PWD="${pwd}"
  wait_ready "$C"
  local login='db.auth(process.env.MONGO_ROOT_USERNAME, process.env.MONGO_ROOT_PWD).ok'
  equals 1 "$(js "$C" "${login}")" 'login'
  stop_clean "$C"
  docker start "$C" >/dev/null
  wait_ready "$C" 2
  equals 1 "$(js "$C" "${login}")" 'login after restart'
  if docker logs "$C" 2>&1 | grep -qF "a\\d"; then die 'password is in the log'; fi
}

# The password of the environment is set on every start, the user itself stays
case_password_env_wins() {
  local id="db.getUser('root').userId.toString()" roles="db.getUser('root').roles.map(r => r.role).sort().join()"
  start "$C" -v "${PREFIX}_data:/var/lib/mongodb" -e MONGO_ROOT_PWD=secret
  wait_ready "$C"
  local before
  before=$(js "$C" "${id}" "${AUTH[@]}")
  [[ -n "${before}" ]] || die 'user has no id'
  js "$C" 'db.createRole({role: "extra", privileges: [], roles: []}); db.grantRolesToUser("root", ["extra"]); db.changeUserPassword("root", "manual")' "${AUTH[@]}" >/dev/null
  equals 1 "$(js "$C" 'db.runCommand({ping: 1}).ok' -u root -p manual)" 'login with manually changed password'

  docker restart "$C" >/dev/null
  wait_ready "$C" 2
  equals "${before}" "$(js "$C" "${id}" "${AUTH[@]}")" 'user id with the password of the environment'
  docker rm -f "$C" >/dev/null

  start "${PREFIX}_2" -v "${PREFIX}_data:/var/lib/mongodb" -e MONGO_ROOT_PWD=changed
  wait_ready "${PREFIX}_2"
  equals "${before}" "$(js "${PREFIX}_2" "${id}" -u root -p changed)" 'user id with a new password in the environment'
  equals 'extra,root' "$(js "${PREFIX}_2" "${roles}" -u root -p changed)" 'roles'
  equals '' "$(js "${PREFIX}_2" "${id}" "${AUTH[@]}" || true)" 'login with the old password'
}

case_empty_values() {
  start "$C" -e MONGO_ROOT_PWD= -e MONGO_MAX_CONNECTIONS= -e MONGO_WIREDTIGER_CACHE_SIZE_GB= -e MONGO_REPLICA_SET_NAME=
  wait_ready "$C"
  equals true "$(js "$C" "${INSERT}")" 'insert without login'
  stop_clean "$C"
}

case_custom_port() {
  start "$C" -e MONGO_PORT=4711 -e MONGO_REPLICA_SET_NAME=rs0
  wait_ready "$C"
  equals "$(docker exec "$C" hostname):4711" "$(js "$C" 'db.hello().primary' --port 4711)" 'primary'
  stop_clean "$C"
}

case_extra_args() {
  start "$C" -e MONGO_EXTRA_ARGS='--directoryperdb --quiet' -e MONGO_MAX_CONNECTIONS=77 -e MONGO_WIREDTIGER_CACHE_SIZE_GB=0.5
  wait_ready "$C"
  equals 'true,77,0.5' "$(js "$C" 'const p = db.adminCommand({getCmdLineOpts: 1}).parsed; [p.storage.directoryPerDB, p.net.maxIncomingConnections, p.storage.wiredTiger.engineConfig.cacheSizeGB].join()')" 'options'
}

case_workdir() {
  start "$C" -w /tmp
  wait_ready "$C"
}

# 8.3 and newer do not run as root any more, volumes of older images belong to root
case_foreign_data_files() {
  docker run --rm --name "${PREFIX}_prepare" --user root --entrypoint bash -v "${PREFIX}_data:/var/lib/mongodb" "${IMAGE}" \
    -c 'touch /var/lib/mongodb/data && chown -R root:root /var/lib/mongodb && chmod 755 /var/lib/mongodb' >/dev/null
  start "$C" -v "${PREFIX}_data:/var/lib/mongodb"
  if [[ -z $(docker image inspect -f '{{.Config.User}}' "${IMAGE}") ]]; then
    wait_ready "$C"
  else
    wait_exit "$C" 10
    equals 'exited/1' "$(state "$C")" 'state without permission'
    docker logs "$C" 2>&1 | grep -q 'ERROR: no write permission for /var/lib/mongodb' || die 'no helpful message'
  fi
}

case_replica_set() {
  start "$C" "${RS[@]}"
  wait_ready "$C"
  equals 'rs0,true' "$(js "$C" 'const h = db.hello(); [h.setName, h.isWritablePrimary].join()' "${AUTH[@]}")" 'replica set'
  equals true "$(js "$C" "${INSERT}" "${AUTH[@]}")" insert
  local key
  key=$(docker exec "$C" cksum /var/lib/mongodb/replica.key)
  stop_clean "$C"
  docker start "$C" >/dev/null
  wait_ready "$C" 2
  for _ in $(seq 1 60); do
    [[ $(js "$C" 'db.hello().isWritablePrimary' "${AUTH[@]}") == true ]] && break
    sleep 0.5
  done
  equals 1 "$(js "$C" "${COUNT}" "${AUTH[@]}")" 'documents after restart'
  equals "${key}" "$(docker exec "$C" cksum /var/lib/mongodb/replica.key)" 'generated key after restart'
}

# e.g. an image update without a fixed hostname
case_replica_set_new_hostname() {
  start "$C" "${RS[@]}" -v "${PREFIX}_data:/var/lib/mongodb"
  wait_ready "$C"
  equals true "$(js "$C" "${INSERT}" "${AUTH[@]}")" insert
  stop_clean "$C"
  docker rm "$C" >/dev/null
  start "${PREFIX}_2" "${RS[@]}" -v "${PREFIX}_data:/var/lib/mongodb"
  wait_ready "${PREFIX}_2"
  equals "$(docker exec "${PREFIX}_2" hostname):27017" "$(js "${PREFIX}_2" 'db.hello().primary' "${AUTH[@]}")" 'primary'
  equals 1 "$(js "${PREFIX}_2" "${COUNT}" "${AUTH[@]}")" 'documents'
}

case_replica_set_password_change() {
  start "$C" "${RS[@]}" --hostname db -v "${PREFIX}_data:/var/lib/mongodb"
  wait_ready "$C"
  stop_clean "$C"
  docker rm "$C" >/dev/null
  start "${PREFIX}_2" -e MONGO_REPLICA_SET_NAME=rs0 -e MONGO_ROOT_PWD=changed --hostname db -v "${PREFIX}_data:/var/lib/mongodb"
  wait_ready "${PREFIX}_2"
  equals 1 "$(js "${PREFIX}_2" 'db.runCommand({ping: 1}).ok' -u root -p changed)" 'login with a new password in the environment'
}

# There must be no moment during a start in which data is readable without login
case_replica_set_no_unauthenticated_access() {
  docker network create "${PREFIX}_net" >/dev/null
  start "$C" "${RS[@]}" --network "${PREFIX}_net" --hostname db --network-alias db
  wait_ready "$C"
  docker run -d --name "${PREFIX}_probe" --network "${PREFIX}_net" --entrypoint mongosh "${IMAGE}" --quiet --nodb --eval '
    let reads = 0, denied = 0;
    const end = Date.now() + 25000;
    while (Date.now() < end) {
      try {
        const c = new Mongo("mongodb://db:27017/?directConnection=true&serverSelectionTimeoutMS=300");
        try { c.getDB("admin").getCollection("system.users").find().toArray(); reads++; } catch (e) { if (e.code === 13) { denied++; } }
        c.close();
      } catch (e) { }
      sleep(20);
    }
    print("RESULT reads=" + reads + " denied=" + (denied > 0));' >/dev/null
  sleep 3
  docker restart "$C" >/dev/null
  wait_ready "$C" 2
  docker wait "${PREFIX}_probe" >/dev/null
  equals 'RESULT reads=0 denied=true' "$(docker logs "${PREFIX}_probe" 2>&1 | grep RESULT)" 'access without login'
}

case_replica_set_two_members() {
  docker network create "${PREFIX}_net" >/dev/null
  local opts=("${RS[@]}" -e MONGO_REPLICA_KEY=c2hhcmVkLWtleQ== --network "${PREFIX}_net")
  start "$C" "${opts[@]}" --hostname a --network-alias a
  start "${PREFIX}_2" "${opts[@]}" --hostname b --network-alias b -e MONGO_REPLICA_SKIP_INIT=true
  wait_ready "$C"
  wait_ready "${PREFIX}_2"
  equals 1 "$(js "$C" 'rs.add("b:27017").ok' "${AUTH[@]}")" 'rs.add'
  local insert_both='db.getSiblingDB("t").c.insertOne({a: 1}, {writeConcern: {w: 2, wtimeout: 30000}}).acknowledged'
  equals true "$(js "$C" "${insert_both}" "${AUTH[@]}")" 'write on both members'
  # stopping a secondary must fit into the grace period as well
  stop_clean "${PREFIX}_2"
  docker start "${PREFIX}_2" >/dev/null
  wait_ready "${PREFIX}_2" 2
  local id="db.getMongo().setReadPref('secondaryPreferred'); db.getSiblingDB('admin').system.users.findOne({user: 'root'}).userId.toString()"
  equals "$(js "$C" "${id}" "${AUTH[@]}")" "$(js "${PREFIX}_2" "${id}" "${AUTH[@]}")" 'user id on both members'
}

case_replica_set_skip_init() {
  local value n=1
  for value in true True 1 yes; do
    start "${PREFIX}_${n}" -e MONGO_REPLICA_SET_NAME=rs0 -e MONGO_REPLICA_SKIP_INIT="${value}"
    n=$((n + 1))
  done
  for n in 1 2 3 4; do
    wait_ready "${PREFIX}_${n}"
    equals 94 "$(js "${PREFIX}_${n}" 'let c; try { rs.status(); } catch (e) { c = e.code; } c')" 'NotYetInitialized'
  done
}

"case_${CASE}"
