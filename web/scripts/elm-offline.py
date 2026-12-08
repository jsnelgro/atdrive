#!/usr/bin/env python3
"""For a sandbox that can't reach package.elm-lang.org (GitHub only): puts web/elm.json's
packages in Elm's package cache, cloned from GitHub at their tags, and writes the registry.dat
Elm reads when it's offline (its format: Elm 0.19.3's builder/src/Deps/Registry.hs). After this,
`elm make` and `elm-test` build without the package site. Not needed anywhere else.

Usage: python3 web/scripts/elm-offline.py
Dependencies are followed: each package's elm.json names ranges; the newest tag in range is used.
"""
import json, os, re, shutil, struct, subprocess, sys

web = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
app = json.load(open(os.path.join(web, "elm.json")))
elm_home = os.environ.get("ELM_HOME", os.path.expanduser("~/.elm"))
dest = os.path.join(elm_home, app["elm-version"], "packages")
os.makedirs(dest, exist_ok=True)
wanted = [
    (name, version)
    for group in ("dependencies", "test-dependencies")
    for kind in ("direct", "indirect")
    for name, version in app[group][kind].items()
]


def tags(pkg):
    out = subprocess.run(["git", "ls-remote", "--tags", f"https://github.com/{pkg}"], capture_output=True, text=True).stdout
    vs = set()
    for line in out.splitlines():
        t = line.split("refs/tags/")[-1].replace("^{}", "")
        if re.fullmatch(r"\d+\.\d+\.\d+", t):
            vs.add(tuple(map(int, t.split("."))))
    return sorted(vs)


def in_range(v, rng):
    m = re.fullmatch(r"\s*(\d+\.\d+\.\d+)\s*<=\s*v\s*<\s*(\d+\.\d+\.\d+)\s*", rng)
    lo, hi = (tuple(map(int, x.split("."))) for x in m.groups())
    return lo <= v < hi


have = {}  # pkg -> version tuple
tagcache = {}
queue = [(p, tuple(map(int, v.split(".")))) for p, v in wanted]
while queue:
    pkg, ver = queue.pop()
    if pkg in have:
        if have[pkg] != ver:
            print(f"note: {pkg} wanted {ver}, have {have[pkg]}", file=sys.stderr)
        continue
    have[pkg] = ver
    vs = ".".join(map(str, ver))
    target = os.path.join(dest, pkg, vs)
    if not os.path.exists(os.path.join(target, "elm.json")):
        shutil.rmtree(target, ignore_errors=True)
        subprocess.run(
            ["git", "-c", "advice.detachedHead=false", "clone", "-q", "--depth", "1", "--branch", vs, f"https://github.com/{pkg}", target],
            check=True,
        )
        shutil.rmtree(os.path.join(target, ".git"), ignore_errors=True)
    meta = json.load(open(os.path.join(target, "elm.json")))
    for dep, rng in meta.get("dependencies", {}).items():
        if dep in have:
            continue
        if dep not in tagcache:
            tagcache[dep] = tags(dep)
        cands = [v for v in tagcache[dep] if in_range(v, rng)]
        queue.append((dep, cands[-1]))


# registry.dat: Data.Binary of Registry { count :: Int, versions :: Map Name KnownVersions }.
def utf8(s):
    b = s.encode()
    return struct.pack(">B", len(b)) + b


def version(v):
    if v[0] < 255 and v[1] < 256 and v[2] < 256:
        return struct.pack(">BBB", *v)
    return struct.pack("<BHHH", 255, *v)


names = sorted(have, key=lambda p: tuple(part.encode() for part in p.split("/")))
# Elm 0.19.3's own binary encoding (builder/src/utils/Bytes): little-endian; int is 64 bits,
# dict32 and list32 counts are 32.
out = struct.pack("<q", len(names)) + struct.pack("<I", len(names))
for p in names:
    a, b = p.split("/")
    out += utf8(a) + utf8(b) + version(have[p]) + struct.pack("<I", 0)
open(os.path.join(dest, "registry.dat"), "wb").write(out)
print(f"{len(names)} packages in {dest}")
