#!/usr/bin/env python3
"""Download the ATM10 mod jars so recipes can be extracted from their data files.

Run with:  python3 -I tools/fetch_mods.py <atm10-client-zip> <out-dir>

Strategy (no API keys needed, nothing is executed, jars are only saved and hashed):
  1. Read overrides/config/crash_assistant/modlist.json from the pack zip (jar names + hashes).
  2. Bulk-resolve Modrinth SHA-1 hashes -> direct download URLs, verify the SHA-1 after download.
  3. For jars Modrinth doesn't have, map manifest fileIDs to names via api.cfwidget.com and
     fetch them from the CurseForge CDN (mediafilez.forgecdn.net).
Writes <out-dir>/mods/*.jar and <out-dir>/report.json (what was fetched / what is missing).
"""
import hashlib, json, os, sys, time, urllib.parse, urllib.request, zipfile

UA = {"User-Agent": "atm-colony-recipe-extractor/0.1"}


def http(url, data=None, headers=None, timeout=60):
    h = dict(UA)
    h.update(headers or {})
    req = urllib.request.Request(url, data=data, headers=h)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def download(url, dest, sha1=None):
    tmp = dest + ".part"
    for attempt in range(3):
        try:
            body = http(url, timeout=300)
            if sha1 and hashlib.sha1(body).hexdigest() != sha1:
                raise ValueError("sha1 mismatch")
            with open(tmp, "wb") as f:
                f.write(body)
            os.replace(tmp, dest)
            return True
        except Exception as e:  # noqa
            print("  retry", attempt + 1, url[:90], e, file=sys.stderr)
            time.sleep(2)
    return False


def main():
    zpath, out = sys.argv[1], sys.argv[2]
    mods_dir = os.path.join(out, "mods")
    os.makedirs(mods_dir, exist_ok=True)
    z = zipfile.ZipFile(zpath)
    manifest = json.loads(z.read("manifest.json"))
    modlist = json.loads(z.read("overrides/config/crash_assistant/modlist.json").decode("utf-8-sig"))
    jars = {k: v for k, v in modlist.items() if k.endswith(".jar")}
    print(len(jars), "jars in modlist,", len(manifest["files"]), "manifest entries")

    have, missing = {}, dict(jars)

    # 1. Modrinth bulk lookup
    by_hash = {v["modrinthHash"]: k for k, v in jars.items() if v.get("modrinthHash")}
    hashes = list(by_hash)
    found = {}
    for i in range(0, len(hashes), 200):
        body = json.dumps({"hashes": hashes[i:i + 200], "algorithm": "sha1"}).encode()
        resp = json.loads(http("https://api.modrinth.com/v2/version_files", body, {"Content-Type": "application/json"}))
        found.update(resp)
    print("modrinth knows", len(found), "of", len(hashes))
    for h, ver in found.items():
        name = by_hash[h]
        f = next((x for x in ver["files"] if x["hashes"].get("sha1") == h), None)
        if not f:
            continue
        dest = os.path.join(mods_dir, name)
        if os.path.exists(dest) or download(f["url"], dest, h):
            have[name] = "modrinth"
            missing.pop(name, None)

    # 2. CurseForge CDN for the rest, names resolved via cfwidget
    for entry in manifest["files"]:
        if not missing:
            break
        pid, fid = entry["projectID"], entry["fileID"]
        try:
            d = json.loads(http("https://api.cfwidget.com/%d" % pid))
        except Exception as e:  # noqa
            print("cfwidget fail", pid, e, file=sys.stderr)
            continue
        time.sleep(0.4)
        cand = [f for f in d.get("files", []) if f["id"] == fid]
        if not cand:
            continue
        name = cand[0]["name"]
        if name not in missing:
            continue
        url = "https://mediafilez.forgecdn.net/files/%d/%d/%s" % (fid // 1000, fid % 1000, urllib.parse.quote(name))
        dest = os.path.join(mods_dir, name)
        if os.path.exists(dest) or download(url, dest):
            have[name] = "curseforge"
            missing.pop(name, None)

    with open(os.path.join(out, "report.json"), "w") as f:
        json.dump({"fetched": have, "missing": sorted(missing)}, f, indent=1)
    print("fetched", len(have), "missing", len(missing))


if __name__ == "__main__":
    main()
