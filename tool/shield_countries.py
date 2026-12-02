"""Pack Natural Earth's public-domain 1:50m map units for local country checks.

Input: geojson/ne_50m_admin_0_map_units.geojson from nvkelso/natural-earth-vector,
tag v5.1.2. Run: python3 tool/shield_countries.py INPUT.geojson
"""
import json
from pathlib import Path
import struct
import sys


def pack(features):
    records = bytearray()
    for feature in features:
        code = feature["properties"]["ISO_A2_EH"]
        if len(code) != 2 or not code.isalpha():
            continue
        shape = feature["geometry"]
        polygons = shape["coordinates"]
        if shape["type"] == "Polygon":
            polygons = [polygons]
        for polygon in polygons:
            rings = [[(round(x * 100), round(y * 100)) for x, y in ring] for ring in polygon]
            xs, ys = zip(*rings[0])
            payload = bytearray(struct.pack(">hhhhH", min(xs), min(ys), max(xs), max(ys), len(rings)))
            for ring in rings:
                payload.extend(struct.pack(">H", len(ring)))
                for point in ring:
                    payload.extend(struct.pack(">hh", *point))
            records.extend(struct.pack(">2sI", code.encode("ascii"), len(payload)))
            records.extend(payload)
    return records


if __name__ == "__main__":
    features = json.loads(Path(sys.argv[1]).read_text())["features"]
    output = Path(__file__).resolve().parents[1] / "assets/shield_countries.bin"
    output.write_bytes(pack(features))
