#!/usr/bin/env bash
set -euo pipefail

mkdir -p data
OUT_CSV="data/parcels.csv"
RAW_FILE="data/county_raw.csv"

# Pass CSV_URL="https://..." or place an exported Clark County Assessor/Treasurer CSV at data/county_raw.csv
if [ -n "${CSV_URL:-}" ]; then
  curl -fsSL "$CSV_URL" -o "$RAW_FILE"
fi

if [ ! -f "$RAW_FILE" ]; then
  echo "No $RAW_FILE found and CSV_URL is not set."
  echo "Obtain Assessor/Treasurer parcel or delinquent data from clarkcountynv.gov (Assessor Data Files / Treasurer),"
  echo "save it as $RAW_FILE (or pass CSV_URL=...), and re-run ./fetch_clark_county_csv.sh."
  exit 1
fi

python3 - << 'PYEOF'
import csv

src_path = "data/county_raw.csv"
dst_path = "data/parcels.csv"

with open(src_path, "r", encoding="utf-8-sig", errors="replace", newline="") as f:
    reader = csv.DictReader(f)
    rows_out = []
    for r in reader:
        norm = { (k or "").strip().upper(): (v or "").strip() for k, v in r.items() }
        apn = norm.get("APN") or norm.get("PARCEL") or norm.get("PARCEL_ID") or ""
        if not apn:
            continue
        owner = norm.get("OWNER") or norm.get("OWNER_NAME") or norm.get("TAXPAYER") or "Unknown Owner"
        addr = norm.get("SITE_ADDRESS") or norm.get("ADDRESS") or norm.get("SITUS_ADDR") or "Address Pending"
        unpaid = norm.get("UNPAID_BALANCE") or norm.get("DELINQUENT_AMT") or norm.get("TAX_DUE") or "0"
        yearly = norm.get("YEARLY_TAX") or norm.get("ANNUAL_TAX") or "0"
        assessed = norm.get("ASSESSED_VAL") or norm.get("ASSESSED_VALUE") or "0"
        sqft = norm.get("SQFT") or norm.get("LIVING_AREA") or norm.get("BLDG_SQFT") or "0"
        fdate = norm.get("FILING_DATE") or "2026-11-19"
        rows_out.append([apn, owner, addr, unpaid, yearly, assessed, sqft, fdate])

with open(dst_path, "w", encoding="utf-8", newline="") as out:
    writer = csv.writer(out)
    writer.writerow(["APN", "OWNER", "SITE_ADDRESS", "UNPAID_BALANCE", "YEARLY_TAX", "ASSESSED_VAL", "SQFT", "FILING_DATE"])
    writer.writerows(rows_out)

print(f"Wrote {len(rows_out)} parcels to {dst_path}")
PYEOF
