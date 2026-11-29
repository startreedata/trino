"""Run exact-result checks against the isolated Trino/Pinot fixture."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import time
from urllib.parse import urlsplit
from urllib.request import Request, urlopen


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("trino")
parser.add_argument("pinot")
parser.add_argument("--host", default="pinot-server")
args = parser.parse_args()


def get(url):
    with urlopen(url, timeout=10) as response:
        return json.load(response)


def query(sql):
    request = Request(
        args.trino + "/v1/statement",
        data=sql.encode(),
        headers={"X-Trino-User": "release-e2e", "X-Trino-Source": "release-e2e"},
    )
    deadline = time.monotonic() + 60
    rows = []
    while time.monotonic() < deadline:
        with urlopen(request, timeout=12) as response:
            result = json.load(response)
        if "error" in result:
            error = result["error"]
            raise RuntimeError(f"{result['id']}: {error['errorName']}: {error['message']}")
        rows.extend(result.get("data", []))
        next_uri = result.get("nextUri")
        if not next_uri:
            return {"id": result["id"], "rows": rows, "stats": result["stats"]}
        path = urlsplit(next_uri)
        request = args.trino + path.path + ("?" + path.query if path.query else "")
    raise TimeoutError(sql)


def expect(sql, rows):
    result = query(sql)
    if result["rows"] != rows:
        raise AssertionError(f"{sql}: expected {rows!r}, got {result['rows']!r}")
    return result


instance = get(args.pinot + "/instances/Server_e2e_opaque")
assert instance["hostName"] == args.host and instance["grpcPort"] == 8090, instance
assert instance.get("shutdownInProgress") is False, instance
version = expect("SELECT version()", [["484"]])
nodes = expect(
    "SELECT coordinator, state FROM system.runtime.nodes ORDER BY coordinator",
    [[False, "active"], [True, "active"]],
)
tables = expect("SHOW TABLES FROM pinot.default", [["trino_e2e"]])
scan_sql = "SELECT id, region, amount FROM pinot.default.trino_e2e ORDER BY id"
scan_rows = [[1, "west", 10], [2, "west", 25], [3, "east", 40], [4, "east", 15], [5, "west", 30]]
scan = expect(scan_sql, scan_rows)
filtered = expect(
    "SELECT id, region, amount FROM pinot.default.trino_e2e WHERE region = 'west' AND amount >= 20 ORDER BY id",
    [[2, "west", 25], [5, "west", 30]],
)
broker = expect('SELECT * FROM pinot.default."SELECT COUNT(*), SUM(amount) FROM trino_e2e"', [[5, 120]])
with ThreadPoolExecutor(max_workers=4) as executor:
    concurrent_scans = list(executor.map(lambda _: expect(scan_sql, scan_rows), range(8)))
print(json.dumps({
    "pinot_instance": instance,
    "trino_version": version["rows"][0][0],
    "nodes": nodes["rows"],
    "tables": tables["rows"],
    "direct_grpc_scan": scan,
    "direct_grpc_filter": filtered,
    "broker_passthrough": broker,
    "parallel_direct_scans": [result["id"] for result in concurrent_scans],
}, indent=2))
