#!/usr/bin/env python3
"""Descarga las paradas de taxi oficiales del Ajuntament de Barcelona (Open Data BCN, CC BY 4.0)
y genera assets/paradas.json para la app. Si algo falla, deja el archivo que ya hay."""
import csv, io, json, re, sys, urllib.request

URLS = [
    "https://opendata-ajuntament.barcelona.cat/data/dataset/ce78ed24-885d-4c94-894c-e49a6c09b357/resource/9a184ad3-c51a-4ec3-ab68-afe0cec47ff2/download",
    "https://opendata-ajuntament.barcelona.cat/data/dataset/ce78ed24-885d-4c94-894c-e49a6c09b357/resource/9a184ad3-c51a-4ec3-ab68-afe0cec47ff2/download/opendatabcn_transports_transports-addicionals_parades-taxi-csv.csv",
]
OUT = "assets/paradas.json"

def decode(b):
    if b[:2] in (b"\xff\xfe", b"\xfe\xff"):
        return b.decode("utf-16")
    try:
        return b.decode("utf-8-sig")
    except UnicodeDecodeError:
        return b.decode("latin-1")

def col(header, *must, avoid=()):
    for h in header:
        k = h.lower()
        if all(m in k for m in must) and not any(a in k for a in avoid):
            return h
    return None

def main():
    raw = None
    for u in URLS:
        try:
            req = urllib.request.Request(u, headers={"User-Agent": "paradas-en-vivo-build"})
            raw = urllib.request.urlopen(req, timeout=60).read()
            if raw:
                break
        except Exception as e:
            print("Descarga fallida:", u, e)
    if not raw:
        print("Sin datos: se mantiene", OUT); return
    text = decode(raw)
    dialect = csv.Sniffer().sniff(text[:5000], delimiters=",;\t")
    rows = list(csv.DictReader(io.StringIO(text), dialect=dialect))
    if not rows:
        print("CSV vacío"); return
    h = list(rows[0].keys())
    print("Columnas:", h)
    c_lat = col(h, "4326", "lat") or col(h, "4326", "y") or col(h, "lat", avoid=("25831",))
    c_lon = col(h, "4326", "lon") or col(h, "4326", "x") or col(h, "lon", avoid=("25831",))
    c_id = col(h, "register_id") or col(h, "id")
    c_name = col(h, "name", avoid=("institution", "road", "district", "neighborhood", "town", "attribute", "type", "values", "secondary"))
    c_road = col(h, "road_name")
    c_num = col(h, "start_street_number")
    if not (c_lat and c_lon):
        print("No encuentro coordenadas; se mantiene", OUT); return
    out, seen = [], set()
    for r in rows:
        try:
            lat = float(str(r[c_lat]).replace(",", ".")); lon = float(str(r[c_lon]).replace(",", "."))
        except Exception:
            continue
        if not (41.2 < lat < 41.6 and 1.9 < lon < 2.4):
            continue
        pid = re.sub(r"[^0-9A-Za-z_-]", "", str(r.get(c_id) or "")) or f"{lat:.5f}_{lon:.5f}".replace(".", "")
        if pid in seen:
            continue
        seen.add(pid)
        nombre = (r.get(c_name) or "").strip() if c_name else ""
        nombre = re.sub(r"^(parada( de)? taxis?|taxi)\s*[-:·]?\s*", "", nombre, flags=re.I)
        nombre = re.sub(r"^[*\s]+", "", nombre).strip()
        if not nombre and c_road:
            nombre = f"{(r.get(c_road) or '').strip()} {(r.get(c_num) or '').strip()}".strip()
        out.append({"id": pid[:40], "n": nombre or "Parada de taxi", "lat": round(lat, 6), "lon": round(lon, 6)})
    if len(out) < 20:
        print("Muy pocas paradas (", len(out), "): se mantiene", OUT); return
    out.sort(key=lambda p: p["n"])
    with open(OUT, "w", encoding="utf-8") as f:
        json.dump(out, f, ensure_ascii=False)
    print("Paradas guardadas:", len(out)); print(out[:5])

if __name__ == "__main__":
    main()
