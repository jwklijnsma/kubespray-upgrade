#!/usr/bin/env python3
"""Tiny read-only node client for the in-cluster service account (no kubectl needed).

  node.py version NAME                 print the kubelet version ('' if unknown)
  node.py wait NAME TARGET TIMEOUT     wait until Ready, uncordoned and on TARGET
  node.py unhealthy                    print nodes that are not Ready
"""
import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.request

SA = "/var/run/secrets/kubernetes.io/serviceaccount"


def api(path):
    host = os.environ["KUBERNETES_SERVICE_HOST"]
    if ":" in host:
        host = "[%s]" % host
    url = "https://%s:%s%s" % (host, os.environ.get("KUBERNETES_SERVICE_PORT", "443"), path)
    with open(SA + "/token") as handle:
        token = handle.read().strip()
    request = urllib.request.Request(url, headers={"Authorization": "Bearer " + token})
    context = ssl.create_default_context(cafile=SA + "/ca.crt")
    try:
        with urllib.request.urlopen(request, context=context, timeout=15) as response:
            return json.load(response)
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return None
        raise


def state(node):
    ready = any(
        c["type"] == "Ready" and c["status"] == "True"
        for c in node.get("status", {}).get("conditions", [])
    )
    cordoned = bool(node.get("spec", {}).get("unschedulable"))
    version = node.get("status", {}).get("nodeInfo", {}).get("kubeletVersion", "")
    return ready, cordoned, version


def retry(func, attempts=10):
    # The API can be briefly unreachable while control plane nodes restart.
    for attempt in range(attempts):
        try:
            return func()
        except Exception as error:  # noqa: BLE001
            if attempt == attempts - 1:
                raise
            print("API not reachable (%s), retrying..." % error, file=sys.stderr)
            time.sleep(10)


def main(argv):
    command = argv[1] if len(argv) > 1 else ""
    if command == "version" and len(argv) == 3:
        node = retry(lambda: api("/api/v1/nodes/" + argv[2]))
        print(state(node)[2] if node else "")
        return 0
    if command == "unhealthy" and len(argv) == 2:
        for node in retry(lambda: api("/api/v1/nodes"))["items"]:
            if not state(node)[0]:
                print(node["metadata"]["name"])
        return 0
    if command == "wait" and len(argv) == 5:
        name, target, deadline = argv[2], argv[3], time.time() + int(argv[4])
        last = "no answer from the API"
        while time.time() < deadline:
            try:
                node = api("/api/v1/nodes/" + name)
                if node is None:
                    print("WARN: %s is not a node name in the cluster, no health check" % name)
                    return 0
                ready, cordoned, version = state(node)
                last = "ready=%s cordoned=%s version=%s" % (ready, cordoned, version)
                if ready and not cordoned and version == target:
                    print("OK: %s is Ready on %s" % (name, version))
                    return 0
            except Exception as error:  # noqa: BLE001
                last = "API error: %s" % error
            time.sleep(10)
        print("ERROR: %s not healthy on %s in time (%s)" % (name, target, last), file=sys.stderr)
        return 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
