#!/usr/bin/env python3
"""Add a TestFlight build to beta groups through the App Store Connect API.

Waits for Apple to finish processing the build, optionally sets the "What to Test"
note, adds the build to each group by name, and submits it for beta review when a
group is external (internal groups need no review).

Env: ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH (path to the .p8). Needs PyJWT[crypto].
Usage: testflight_groups.py --build 42 --groups Family[,Kids] [--what-to-test-file notes.txt]
"""
import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request

import jwt

APP_ID = "6844325974"  # Family Control – Chores
API = "https://api.appstoreconnect.apple.com/v1"


def token():
    with open(os.environ["ASC_KEY_PATH"]) as f:
        key = f.read()
    now = int(time.time())
    return jwt.encode(
        {"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 1200, "aud": "appstoreconnect-v1"},
        key, algorithm="ES256", headers={"kid": os.environ["ASC_KEY_ID"], "typ": "JWT"})


def call(method, path, body=None, ok=(200, 201, 204)):
    req = urllib.request.Request(API + path, method=method,
                                 data=json.dumps(body).encode() if body is not None else None)
    req.add_header("Authorization", "Bearer " + token())
    req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as e:
        raw = e.read().decode(errors="replace")
        if e.code in ok:
            return e.code, {}
        return e.code, {"error": raw}


def wait_for_build(version, minutes):
    deadline = time.time() + minutes * 60
    while True:
        code, res = call("GET", f"/builds?filter[app]={APP_ID}&filter[version]={version}"
                                "&fields[builds]=version,processingState,usesNonExemptEncryption")
        if code != 200:
            sys.exit(f"Looking up build {version} failed: {code} {res}")
        data = res.get("data", [])
        state = data[0]["attributes"]["processingState"] if data else "NOT_FOUND_YET"
        print(f"Build {version}: {state}", flush=True)
        if state == "VALID":
            return data[0]
        if state in ("FAILED", "INVALID"):
            sys.exit(f"Build {version} is {state} in App Store Connect")
        if time.time() > deadline:
            sys.exit(f"Gave up after {minutes} min waiting for build {version}")
        time.sleep(30)


def set_what_to_test(build_id, text):
    code, res = call("GET", f"/builds/{build_id}/betaBuildLocalizations")
    locs = [l for l in res.get("data", []) if l["attributes"]["locale"] == "en-US"]
    if locs:
        code, res = call("PATCH", f"/betaBuildLocalizations/{locs[0]['id']}", {"data": {
            "type": "betaBuildLocalizations", "id": locs[0]["id"], "attributes": {"whatsNew": text}}})
    else:
        code, res = call("POST", "/betaBuildLocalizations", {"data": {
            "type": "betaBuildLocalizations", "attributes": {"locale": "en-US", "whatsNew": text},
            "relationships": {"build": {"data": {"type": "builds", "id": build_id}}}}})
    if code not in (200, 201):
        sys.exit(f"Setting What to Test failed: {code} {res}")
    print("What to Test note set")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--build", required=True, help="build number (CFBundleVersion)")
    p.add_argument("--groups", required=True, help="comma-separated beta group names")
    p.add_argument("--what-to-test-file")
    p.add_argument("--wait-minutes", type=int, default=45)
    a = p.parse_args()

    build = wait_for_build(a.build, a.wait_minutes)
    bid = build["id"]

    if build["attributes"].get("usesNonExemptEncryption") is None:
        call("PATCH", f"/builds/{bid}", {"data": {"type": "builds", "id": bid,
                                                  "attributes": {"usesNonExemptEncryption": False}}})

    if a.what_to_test_file:
        with open(a.what_to_test_file) as f:
            set_what_to_test(bid, f.read().strip())

    code, res = call("GET", f"/apps/{APP_ID}/betaGroups?limit=50&fields[betaGroups]=name,isInternalGroup,hasAccessToAllBuilds")
    groups = {g["attributes"]["name"]: g for g in res.get("data", [])}
    failed = False
    for name in [n.strip() for n in a.groups.split(",") if n.strip()]:
        g = groups.get(name)
        if not g:
            print(f"No beta group named {name!r} (have: {', '.join(groups)})"); failed = True; continue
        if g["attributes"].get("hasAccessToAllBuilds"):
            print(f"{name} gets every build automatically; nothing to add"); continue
        code, res = call("POST", f"/betaGroups/{g['id']}/relationships/builds",
                         {"data": [{"type": "builds", "id": bid}]})
        if code not in (200, 201, 204):
            print(f"Adding build {a.build} to {name} failed: {code} {res}"); failed = True; continue
        print(f"Build {a.build} added to {name}")
        if not g["attributes"]["isInternalGroup"]:
            code, res = call("POST", "/betaAppReviewSubmissions", {"data": {
                "type": "betaAppReviewSubmissions",
                "relationships": {"build": {"data": {"type": "builds", "id": bid}}}}})
            if code in (200, 201):
                print(f"Build {a.build} submitted for beta review ({name} is external)")
            elif code == 409:
                print(f"Build {a.build} already submitted for beta review: {res}")
            else:
                print(f"Beta review submission failed: {code} {res}"); failed = True
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
