#!/usr/bin/env python3
"""Barcodes -> nutrition facts and a milk check on the ingredients.

Every live photo with a retail barcode (books and magazines aside), in any collection, gets its
product looked up once:

    nutrition/<upc> = {"upc", "name", "serving", "per": "serving" | "100g", "kcal", "fat_g", "sat_fat_g",
                       "carbs_g", "sugars_g", "fiber_g", "protein_g", "sodium_mg", "ingredients",
                       "milk": "contains" | "may contain" | "none listed" | "unknown", "milk_hits": [...],
                       "badges": [{"text", "level": "bad" | "warn" | "ok"}], "from": "label" | "off",
                       "off": {...} | {}, "label": {..., "photo": token, "linked": "same photo" | "scan 40s away"}}

Two sources, the label winning field by field:

  off     Open Food Facts (nutriments, ingredients, declared allergens and traces), cached in the record.
  label   a photo of the package's nutrition panel / ingredient list, read by the `nutrition-label`
          vision transform (vision_transforms.py -> photo meta `nutrition`, `ingredients`). It belongs
          to the barcode in the same photo, or else to the nearest barcode scan in the same collection
          taken within LINK_SECONDS of it: scan the code, then shoot the back of the box.

The milk check is `dairy.milk_scan()`: plain word matching over the ingredient text, so it is exactly as
good as that text. "none listed" means no milk word was found in what was read. It does not mean
the product is milk-free: text can be missing, cut off, misread or out of date. Read the package
when it matters.

`badges` is what clients draw wherever the code shows up (they know nothing about milk).

    ./nutrition.py [--follow | --rewind]      # or via pantry_orders.py, which imports this
    ./nutrition.py --scan "sugar, whey powder, cocoa butter"
"""
import datetime
import json
import os
import re
import urllib.error
import urllib.request

from dairy import BADGES, milk_scan
from snapz import run, transform

LOOKUP = os.environ.get("SNAPZ_UPC_LOOKUP", "1") != "0"
LINK_SECONDS = int(os.environ.get("SNAPZ_LABEL_LINK_SECONDS", "180"))

# ---- sources ---------------------------------------------------------------------------------

FACTS = ("kcal", "fat_g", "sat_fat_g", "carbs_g", "sugars_g", "fiber_g", "protein_g", "sodium_mg")
_OFF_KEYS = {"kcal": "energy-kcal", "fat_g": "fat", "sat_fat_g": "saturated-fat", "carbs_g": "carbohydrates",
             "sugars_g": "sugars", "fiber_g": "fiber", "protein_g": "proteins", "sodium_mg": "sodium"}


def upc_key(code):
    code = str(code).strip()
    return code[1:] if len(code) == 13 and code.isdigit() and code[0] == "0" else code


def is_item(code):
    """A retail product code that could be food: not a QR code, and not a book or magazine (ISBN / ISSN prefixes)."""
    code = str(code).strip()
    return code.isdigit() and len(code) in (8, 12, 13, 14) and not (len(code) == 13 and code[:3] in ("977", "978", "979"))


def _num(v):
    try:
        return round(float(v), 2)
    except (TypeError, ValueError):
        return None


def off_facts(upc):
    """Open Food Facts' view of a product: {} when they do not know it, None when the lookup failed (ask again later)."""
    if not LOOKUP:
        return None
    fields = "product_name,serving_size,nutriments,ingredients_text_en,ingredients_text,allergens_tags,traces_tags"
    url = f"https://world.openfoodfacts.org/api/v2/product/{upc.zfill(13) if upc.isdigit() else upc}.json?fields={fields}"
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "snapz-nutrition/1.0"})
        with urllib.request.urlopen(req, timeout=8) as r:
            p = json.load(r).get("product") or {}
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return {}
        print(f"nutrition lookup {upc} failed: {e}")
        return None
    except Exception as e:
        print(f"nutrition lookup {upc} failed: {e}")
        return None
    n = p.get("nutriments") or {}
    per = "serving" if any(n.get(f"{k}_serving") is not None for k in _OFF_KEYS.values()) else "100g"
    out = {"name": p.get("product_name") or None, "serving": p.get("serving_size") or None, "per": per}
    for ours, theirs in _OFF_KEYS.items():
        v = _num(n.get(f"{theirs}_{per}"))
        if v is not None:
            out[ours] = round(v * 1000, 1) if ours == "sodium_mg" else v  # they give sodium in grams
    out["ingredients"] = (p.get("ingredients_text_en") or p.get("ingredients_text") or "").strip() or None
    out["allergens"] = [t.split(":")[-1] for t in p.get("allergens_tags") or []]
    out["traces"] = [t.split(":")[-1] for t in p.get("traces_tags") or []]
    return {k: v for k, v in out.items() if v not in (None, [], "")}


def label_facts(photo):
    """What the nutrition-label reader left on a photo, in this record's shape; None when it read nothing."""
    meta = photo.get("meta") or {}
    n = meta.get("nutrition") if isinstance(meta.get("nutrition"), dict) else {}
    ingredients = meta.get("ingredients") if isinstance(meta.get("ingredients"), str) else None
    out = {k: _num(n.get(k)) for k in FACTS if _num(n.get(k)) is not None}
    if n.get("serving"):
        out["serving"] = str(n["serving"])[:60]
    if out:
        out["per"] = "serving"
    if ingredients and ingredients.strip():
        out["ingredients"] = ingredients.strip()
    if isinstance(meta.get("allergens"), list) and meta["allergens"]:
        out["allergens"] = [str(a)[:40] for a in meta["allergens"][:12]]
    if not out:
        return None
    if "ingredients" in out:
        out["complete"] = (meta.get("milk") or {}).get("complete") is True if isinstance(meta.get("milk"), dict) else False
    out["photo"] = photo["token"]
    return out


def _when(at):
    try:
        return datetime.datetime.fromisoformat(str(at).replace("Z", "+00:00")).timestamp()
    except ValueError:
        return 0.0


def _owner(photo, sz):
    """(upc, how) the label in this photo belongs to: its own barcode, else the nearest scan around it."""
    own = [upc_key(b) for b in photo["barcodes"] if is_item(b)]
    if own:
        return own[0], "same photo"
    at, best = _when(photo["taken_at"]), None
    for other in sz.photos(photo["collection"]):  # newest first
        gap = _when(other["taken_at"]) - at
        if gap < -LINK_SECONDS:
            break
        codes = [upc_key(b) for b in other["barcodes"] if is_item(b)]
        if codes and abs(gap) <= LINK_SECONDS and other["token"] != photo["token"] and (best is None or abs(gap) < best[0]):
            best = (abs(gap), codes[0])
    return (best[1], f"scan {int(best[0])}s away") if best else (None, None)


def compose(upc, off, label):
    """The record for a product from its two sources (either may be empty). Pure."""
    looked_up = off is not None  # None = the lookup has not succeeded yet: leave it out so it is tried again
    off, label = off or {}, label or {}
    rec = {"upc": upc, "name": off.get("name")}
    # Numbers come from one panel, never mixed: a label's serving does not go with a database's per-100g sugar.
    numbers = label if any(k in label for k in FACTS) else off
    for k in ("serving", "per") + FACTS:
        if numbers.get(k) is not None:
            rec[k] = numbers[k]
    text = label if label.get("ingredients") else off
    rec["ingredients"] = text.get("ingredients")
    rec.update(milk_scan(text.get("ingredients"), allergens=(label.get("allergens") or []) + (off.get("allergens") or []), traces=off.get("traces") or []))
    # A label read that ran off the edge of the photo cannot clear a product.
    if rec["milk"] == "none listed" and text is label and not label.get("complete"):
        rec["milk"] = "unknown"
    rec["badges"] = [BADGES[rec["milk"]]] if rec["milk"] in BADGES else []
    rec["from"] = "label" if label else "off" if off else None
    if looked_up:
        rec["off"] = off
    if label:
        rec["label"] = label
    return {k: v for k, v in rec.items() if v is not None}


@transform("photos", consumer="nutrition", sink="nutrition")
def nutrition(photo, sz):
    live = not photo.get("deleted_at")
    label = label_facts(photo) if live else None
    codes = list(dict.fromkeys(upc_key(b) for b in photo["barcodes"] if is_item(b))) if live else []
    owner, how = _owner(photo, sz) if label else (None, None)
    for upc in dict.fromkeys(codes + ([owner] if owner else [])):
        rec = sz.get_record("nutrition", upc) or {}
        off = rec.get("off")
        if off is None:
            off = off_facts(upc)
            if off is None and not (label and upc == owner):
                continue  # lookup failed and nothing else to say: the next scan of it asks again
        mine = dict(label, linked=how) if label and upc == owner else rec.get("label")
        yield upc, compose(upc, off, mine)
    # A label photo that was deleted, or re-read and found empty, takes its facts back.
    if not label:
        for r in sz.records("nutrition"):
            if (r["v"].get("label") or {}).get("photo") == photo["token"]:
                yield r["k"], compose(r["k"], r["v"].get("off"), None)


if __name__ == "__main__":
    import sys

    if "--scan" in sys.argv:
        print(json.dumps(milk_scan(" ".join(sys.argv[sys.argv.index("--scan") + 1:]))))
    else:
        run()
