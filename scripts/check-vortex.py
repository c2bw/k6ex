"""Cross-check a small k6 fixture with the upstream Python reader (vortex-data 0.97.0)."""
from datetime import datetime
import json
from pathlib import Path
import re
import subprocess
import tempfile

import vortex


def nanos(text):
    base, fraction, zone = re.fullmatch(
        r"(.{19})(?:\.(\d{1,9}))?(Z|[+-]\d\d:\d\d)", text
    ).groups()
    seconds = int(datetime.fromisoformat(base + zone.replace("Z", "+00:00")).timestamp())
    return seconds * 10**9 + int((fraction or "").ljust(9, "0"))


def check(source, root):
    output = subprocess.check_output([
        "mix", "k6ex.import", str(source), "--storage", "vortex",
        "--results-dir", root, "--json",
    ], text=True)
    manifest = json.loads(output.splitlines()[-1])
    path = Path(manifest["path"]) / manifest["artifacts"]["samples"]
    table = vortex.open(str(path))
    points = [json.loads(line) for line in source.read_text().splitlines()]
    points = [p for p in points if p["type"] == "Point"]
    assert len(table) == len(points) == manifest["sample_count"]
    for i, (row, point) in enumerate(zip(table.scan().read_all().to_pylist(), points, strict=True)):
        data = point["data"]
        assert row["seq"] == i and row["metric"] == point["metric"]
        assert row["timestamp_ns"] == nanos(data["time"])
        assert row["value"] == float(data["value"])
        if type(data["value"]) is int:
            assert row["integer_value"] == str(data["value"])
        assert row["tags_present"] == ("tags" in data)
        tags = json.loads(row["extra_tags_json"] or "null")
        for key in manifest["storage"]["promoted_tags"]:
            if row[key] is not None:
                tags[key] = row[key]
        assert tags == data.get("tags")
        record = {k: v for k, v in point.items() if k not in ("type", "metric", "data")}
        extra = {k: v for k, v in data.items() if k not in ("time", "value", "tags")}
        meta = {k: v for k, v in [("record", record), ("data", extra)] if v}
        assert json.loads(row["metadata_json"] or "{}") == meta
    print(source.name, len(points), "rows verified")


with tempfile.TemporaryDirectory() as root:
    for source in sorted(Path("test/fixtures/k6").glob("*.ndjson")):
        check(source, root)
