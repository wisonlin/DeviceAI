"""Generate the small offline city catalog from a GeoNames cities15000 snapshot."""
import argparse
import json
from pathlib import Path
import unicodedata
import zipfile

from prepare_photo_query import ROOT, sha256

SOURCE_URL = "https://download.geonames.org/export/dump/cities15000.zip"


def cjk(value):
    return any("\u3040" <= c <= "\u30ff" or "\u3400" <= c <= "\u9fff" or "\uac00" <= c <= "\ud7a3"
               for c in value)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("snapshot", type=Path)
    snapshot = parser.parse_args().snapshot
    rows = []
    with zipfile.ZipFile(snapshot) as archive:
        for row in archive.read("cities15000.txt").decode().splitlines():
            fields = row.split("\t")
            geo_id, name, ascii_name, alternate, lat, lon = fields[:6]
            if fields[6] != "P":
                continue
            country = fields[8]
            population = int(fields[14] or 0)
            names = [name, ascii_name] + [a for a in alternate.split(",") if cjk(a)]
            keys = {unicodedata.normalize("NFKC", a).lower().strip() for a in names if 2 <= len(a.strip()) <= 60}
            titles = [a for a in alternate.split(",") if len(a) >= 2 and all("\u3400" <= c <= "\u9fff" for c in a)]
            preferred = min(titles, key=len, default=name) if country in ("CN", "TW", "HK", "MO", "JP") else name
            # City matching is approximate around its center. A large metro
            # needs a wider search than a small town. No administrative polygon is implied.
            radius = 35 if population >= 2_000_000 else 23 if population >= 400_000 else 12
            rows.append((int(geo_id), preferred, country, round(float(lat), 5), round(float(lon), 5), radius,
                         population, sorted(keys)))
    rows.sort(key=lambda row: (-row[6], row[0]))
    catalog = ROOT / "Resources/PhotoPlaces.tsv"
    catalog.write_text("".join("\t".join(map(str, row[:-1])) + "\t" + "\t".join(row[-1]) + "\n" for row in rows))
    manifest = {
        "source": SOURCE_URL, "license": "CC BY 4.0", "attribution": "GeoNames (https://www.geonames.org/)",
        "downloadBytes": snapshot.stat().st_size, "sourceSHA256": sha256(snapshot),
        "catalogBytes": catalog.stat().st_size, "catalogSHA256": sha256(catalog),
        "cities": len(rows), "generatorSHA256": sha256(Path(__file__))
    }
    (ROOT / "Models/photo-places-source.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(json.dumps(manifest, indent=2))


if __name__ == "__main__":
    main()
