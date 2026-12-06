#!/usr/bin/env python3
"""Turn the readable panel view into the file the GL.iNet panel loads.

    bundle_view.py <staged-ui-package-dir>

The panel requests /views/<package>.common.js and nginx (gzip_static) answers
with the <package>.common.js.gz next to it, so that is the one file to ship.
The English strings are inlined on the way: the i18n JSON stays the single
place they are written, and the view still has them when the panel runs in a
language this package has no translation for.
"""
import gzip
import json
import pathlib
import sys

PACKAGE = "gl-sdk4-ui-dnsttview"
PLACEHOLDER = "__DNSTT_I18N_EN__"

www = pathlib.Path(sys.argv[1]) / "data" / "www"
source = www / "views" / "view.js"

strings = json.loads((www / "i18n" / f"{PACKAGE}.en.json").read_text(encoding="utf-8"))["dnstt"]
script = source.read_text(encoding="utf-8")
if script.count(PLACEHOLDER) != 1:
    sys.exit(f"{source}: expected exactly one {PLACEHOLDER}")
script = script.replace(PLACEHOLDER, json.dumps(strings, ensure_ascii=False))

bundle = www / "views" / f"{PACKAGE}.common.js.gz"
with open(bundle, "wb") as f:
    with gzip.GzipFile(fileobj=f, mode="wb", mtime=0, filename="") as gz:
        gz.write(script.encode("utf-8"))
source.unlink()
print(f"bundled {bundle.name} ({bundle.stat().st_size} bytes)")
