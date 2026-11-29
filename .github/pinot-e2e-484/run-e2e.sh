#!/usr/bin/env bash
# Exercise the published 484 connector in stock Trino and a disposable Pinot cluster.
set -euo pipefail

fixture=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
evidence=${1:-"$fixture/evidence"}
mkdir -p "$evidence"
evidence=$(cd -- "$evidence" && pwd)
work=$(mktemp -d "$fixture/.pinot-e2e.XXXXXXXX")
network="trino484-e2e-${work##*.}"
pinot=apachepinot/pinot:1.5.1
trino=trinodb/trino:484
labels=(zk pinot-controller pinot-broker pinot-server pinot-server-moved trino-coordinator trino-worker)
network_created=false

cleanup() {
    status=$?
    trap - EXIT
    if [[ "$network_created" == true ]]; then
        for role in "${labels[@]}"; do
            name="$network-$role"
            if docker container inspect "$name" >/dev/null 2>&1; then
                docker logs "$name" > "$evidence/$role.log" 2>&1 || true
                docker rm -f "$name" >/dev/null || true
            fi
        done
        docker network rm "$network" >/dev/null || true
    fi
    rm -rf -- "$work"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

wait_for() {
    local description=$1 seconds=$2
    shift 2
    local end=$((SECONDS + seconds))
    until "$@"; do
        if (( SECONDS >= end )); then
            printf 'Timed out waiting for %s\n' "$description" >&2
            return 1
        fi
        sleep 1
    done
}

http() {
    curl --fail-with-body --silent --show-error --max-time 8 "$@"
}

pinot_container() {
    local role=$1 memory=$2 heap=$3 log=$4
    shift 4
    docker run --pull=never --detach --name "$network-$role" --hostname "$role" \
        --network "$network" --network-alias "$role" --memory "$memory" \
        --env "JAVA_OPTS=-Xmx$heap -XX:ActiveProcessorCount=2 -Dlog4j2.configurationFile=conf/$log" \
        "$@"
}

pinot_admin() {
    docker run --pull=never --rm --network "$network" --memory 850m \
        --user "$(id -u):$(id -g)" \
        --env 'JAVA_OPTS=-Xmx420m -XX:ActiveProcessorCount=2 -Dlog4j2.configurationFile=conf/log4j2.xml' \
        --mount "type=bind,src=$work,dst=/work" "$pinot" "$@"
}

start_server() {
    local hostname=$1 config=$2
    pinot_container "$hostname" 950m 420m pinot-server-log4j2.xml \
        --mount "type=bind,src=$config,dst=/fixture/server.properties,readonly" \
        "$pinot" StartServer -clusterName pinot -zkAddress zk:2181 -configFileName /fixture/server.properties
}

server_ready() {
    local hostname=$1
    http "$controller/instances/Server_e2e_opaque" > "$evidence/instance-$hostname.json" 2>/dev/null &&
        python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(not (d.get("hostName")==sys.argv[2] and d.get("grpcPort")==8090 and d.get("shutdownInProgress") is False and "DefaultTenant_OFFLINE" in d.get("tags", [])))' \
            "$evidence/instance-$hostname.json" "$hostname"
}

broker_ready() {
    http "$broker/health" >/dev/null 2>&1 &&
        http "$controller/instances/Broker_pinot-broker_8099" 2>/dev/null |
        python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit("DefaultTenant_BROKER" not in d.get("tags", []))' 2>/dev/null
}

fixture_query() {
    local output=$1
    http -H 'Content-Type: application/json' --data '{"sql":"SELECT COUNT(*),SUM(amount) FROM trino_e2e"}' \
        "$broker/query/sql" > "$output" 2>/dev/null &&
        python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(not (not d.get("exceptions") and d.get("resultTable", {}).get("rows")==[[5,120]] and d.get("numServersResponded")==1))' "$output"
}

trino_ready() {
    local info
    info=$(http "$coordinator/v1/info" 2>/dev/null) || return 1
    python3 -c 'import json,sys; d=json.loads(sys.argv[1]); sys.exit(d.get("starting") is not False)' "$info"
}

check_queries() {
    local hostname=$1
    python3 "$fixture/check.py" "$coordinator" "$controller" --host "$hostname" \
        > "$evidence/queries-$hostname.json" 2> "$evidence/queries-$hostname.stderr"
}

archive="$work/trino-pinot-484-startree.1.zip"
curl --fail --location --silent --show-error --retry 2 --max-time 180 \
    --output "$archive" \
    'https://github.com/startreedata/trino/releases/download/484-startree.1/trino-pinot-484-startree.1.zip'
printf '%s  %s\n' '50b404b43289a4fc9d2072fd40a36a745966cc09d15c80dcdd7f6690c9c8fc2c' "$archive" | shasum -a 256 -c
unzip -q "$archive" -d "$work"
docker pull "$trino"
docker pull "$pinot"
docker image inspect "$trino" "$pinot" > "$evidence/images.json"
docker network create "$network"
network_created=true

pinot_container zk 384m 192m log4j2.xml "$pinot" StartZookeeper -zkPort 2181 -dataDir /tmp/trino-e2e-zk
pinot_container pinot-controller 850m 420m pinot-controller-log4j2.xml -p 127.0.0.1::9000 \
    --mount "type=bind,src=$fixture/controller.properties,dst=/fixture/controller.properties,readonly" \
    "$pinot" StartController -configFileName /fixture/controller.properties
controller="http://$(docker port "$network-pinot-controller" 9000/tcp)"
wait_for 'Pinot controller' 90 http "$controller/health"

pinot_container pinot-broker 850m 420m pinot-broker-log4j2.xml -p 127.0.0.1::8099 \
    --mount "type=bind,src=$fixture/broker.properties,dst=/fixture/broker.properties,readonly" \
    "$pinot" StartBroker -clusterName pinot -zkAddress zk:2181 -configFileName /fixture/broker.properties
broker="http://$(docker port "$network-pinot-broker" 8099/tcp)"
start_server pinot-server "$fixture/server.properties"
wait_for 'broker registration' 90 broker_ready
wait_for 'server registration and startup' 90 server_ready pinot-server

http -H 'Content-Type: application/json' --data @"$fixture/schema.json" "$controller/schemas"
http -H 'Content-Type: application/json' --data @"$fixture/table.json" "$controller/tables"
cp "$fixture/schema.json" "$fixture/table.json" "$work"
cp -R "$fixture/data" "$work/data"
pinot_admin CreateSegment -dataDir /work/data -format JSON -outDir /work/segments \
    -tableConfigFile /work/table.json -schemaFile /work/schema.json > "$evidence/segment-create.log" 2>&1
test -d "$work/segments/trino_e2e_0"
pinot_admin UploadSegment -controllerHost pinot-controller -controllerPort 9000 \
    -segmentDir /work/segments -tableName trino_e2e -tableType OFFLINE > "$evidence/segment-upload.log" 2>&1
wait_for 'Pinot reference result' 90 fixture_query "$evidence/pinot-reference.json"

for role in coordinator worker; do
    publish=()
    if [[ "$role" == coordinator ]]; then
        publish=(-p 127.0.0.1::8080)
    fi
    docker run --pull=never --detach --name "$network-trino-$role" --hostname "trino-$role" \
        --network "$network" --network-alias "trino-$role" ${publish[@]+"${publish[@]}"} --memory 1500m \
        --mount "type=bind,src=$fixture/$role.properties,dst=/etc/trino/config.properties,readonly" \
        --mount "type=bind,src=$fixture/jvm.config,dst=/etc/trino/jvm.config,readonly" \
        --mount "type=bind,src=$work/trino-pinot-484,dst=/usr/lib/trino/plugin/pinot,readonly" \
        --mount "type=bind,src=$fixture/pinot.properties,dst=/etc/trino/catalog/pinot.properties,readonly" "$trino"
done
coordinator="http://$(docker port "$network-trino-coordinator" 8080/tcp)"
wait_for 'Trino coordinator' 100 trino_ready
wait_for 'initial Trino checks' 90 check_queries pinot-server
printf 'Initial broker and direct gRPC queries passed.\n'

# Keep the instance ID stable while the old address disappears from the Docker network.
sed 's/^pinot.server.netty.host=pinot-server$/pinot.server.netty.host=pinot-server-moved/' \
    "$fixture/server.properties" > "$work/server-moved.properties"
docker stop --time 15 "$network-pinot-server"
docker logs "$network-pinot-server" > "$evidence/pinot-server.log" 2>&1
docker rm "$network-pinot-server"
start_server pinot-server-moved "$work/server-moved.properties"
wait_for 'updated server hostname and startup' 90 server_ready pinot-server-moved
wait_for 'Pinot reference result after hostname change' 90 fixture_query "$evidence/pinot-reference-after-move.json"
wait_for 'Trino checks after hostname change' 90 check_queries pinot-server-moved
printf 'Broker and direct gRPC queries passed after the Pinot server moved.\n'
