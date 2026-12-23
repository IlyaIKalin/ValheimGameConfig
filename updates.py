"""Check Thunderstore releases. Never write to the installed game."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
from io import BytesIO
import json
from pathlib import Path
import re
from urllib.request import Request, urlopen
from zipfile import ZipFile

root = Path(__file__).resolve().parent
def read(url):
    with urlopen(Request(url, headers={"User-Agent": "ValheimPackUpdater/1.0"}), timeout=45) as response:
        return response.read()

def check(mod, download):
    package = mod["package"]
    data = json.loads(read("https://thunderstore.io/api/experimental/package/" + package + "/"))
    release = data["latest"]
    listings = [x for x in data["community_listings"] if x["community"] == "valheim"]
    if not listings or listings[0]["review_status"] == "rejected" or data["is_deprecated"] or not release["is_active"]:
        raise ValueError("inactive, delisted or rejected")
    new = release["version_number"]
    old = mod["version"]
    if not re.fullmatch(r"\d+\.\d+\.\d+", new) or release["namespace"] + "/" + release["name"] != package:
        raise ValueError("unexpected package metadata")
    if old == new:
        return old + " OK"
    if tuple(map(int, new.split("."))) < tuple(map(int, old.split("."))):
        raise ValueError("latest version is older than installed")
    status = old + " -> " + new
    if release["dependencies"] != mod["dependencies"]:
        status += " dependencies changed"
    if download:
        content = read(f"https://thunderstore.io/package/download/{package}/{new}/")
        with ZipFile(BytesIO(content)) as z:
            manifest = json.loads(z.read("manifest.json").decode("utf-8-sig"))
            if z.testzip() or manifest["name"] != release["name"] or manifest["version_number"] != new or manifest["dependencies"] != release["dependencies"]:
                raise ValueError("archive validation failed")
        target = root / "dists" / "updates" / (package.replace("/", "-") + "-" + new + ".zip")
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(content)
        status += " downloaded SHA256=" + sha256(content).hexdigest()
    return status

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--download", action="store_true")
    args = parser.parse_args()
    mods = json.loads((root / "mods.json").read_text(encoding="utf-8"))
    failed = False
    with ThreadPoolExecutor(4) as pool:
        jobs = [(m["package"], pool.submit(check, m, args.download)) for m in mods]
        for package, job in jobs:
            try:
                print(package, job.result())
            except Exception as error:
                print(package, "ERROR", error)
                failed = True
    raise SystemExit(int(failed))
