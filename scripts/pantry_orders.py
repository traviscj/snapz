#!/usr/bin/env python3
"""Pantry UPC scans -> stock and a grocery list.

A barcode says which item, not what happened to it. The verb is `meta.action`, picked when the
photo is filed into the pantry (inbox triage, or a sticky mode in the capture HUD when shooting
straight into it). This script owns that vocabulary: it registers the pantry's action set on
startup and is the only thing that gives the names meaning.

    (none)         "we need this"                                           -> want += 1
    out            the shelf is empty, and we need it                       -> stock = 0, want += 1
    consume        used `meta.qty` (default 1) of it                        -> stock -= qty
    purchase       bought qty                                               -> stock += qty, want = 0
    count          counted the shelf                                        -> stock  = qty

The list can be worked without a photo too. The script declares verbs for the two namespaces it
writes (`action_sets/order_items`, `action_sets/stock`: see "record actions" in snapz.py), and
whatever a client appends to `action_log` for them is folded in at the time it was tapped:

    order_items:  bought qty -> purchase     drop -> want = 0 (not buying it after all)
    stock:        consume / out / purchase / count, as above

Everything is kept per item in one record, in time order:

    stock/<upc> = {"upc", "name", "qty", "known", "want", "want_photos": [tokens], "last_wanted_at",
                   "events": {photo token | "log:<key>": [at, action, qty]}, "last_action", "last_at"}

`known` is false until an `out` or `count` gives a baseline; before that `qty` is only the net of
what was scanned (it can be negative). An item is wanted when its latest want is later than its
latest purchase or drop. The record is a pure function of the live scans and log entries: replaying
the feeds changes nothing, deleting or moving a mis-scan out of the pantry undoes it, and deleting
a log entry undoes that tap (the item comes back on the list).

The grocery list is derived from `stock`, one record per wanted item:

    order_items/<upc> = {"upc", "name", "brand", "size", "qty", "photos": [tokens], "last_scanned_at", "have"?}

Codes are filed under their UPC-A form: an EAN-13 with a leading 0 is the same item as the 12
digits after it (phones report the former, some decoders the latter).

    ./pantry_orders.py            # catch up and exit (cron)
    ./pantry_orders.py --follow   # keep running
    ./pantry_orders.py --rewind   # rebuild from the start of the feeds
"""
import datetime
import json
import os
import urllib.error
import urllib.request

import nutrition  # noqa: F401  (importing registers it: barcodes -> nutrition facts and the milk check, same process)
from snapz import run, transform

LOOKUP = os.environ.get("SNAPZ_UPC_LOOKUP", "1") != "0"
PANTRY = os.environ.get("SNAPZ_PANTRY", "pantry")

ACTION_SET = [
    {"name": "consume", "label": "USE −", "qty": True},
    {"name": "out", "label": "OUT =0"},
    {"name": "purchase", "label": "BUY +", "qty": True},
    {"name": "count", "label": "COUNT =", "qty": True},
]
ACTIONS = tuple(a["name"] for a in ACTION_SET)

# Verbs for the records this script writes. A tap is an `action_log` entry; LOG_VERBS says what it means here.
RECORD_ACTIONS = {
    "order_items": {"title": "groceries", "icon": "🛒", "actions": [
        {"name": "bought", "label": "GOT IT", "qty": True},
        {"name": "drop", "label": "DROP"},
    ]},
    "stock": {"title": "stock", "icon": "📦", "actions": ACTION_SET},
}
LOG_VERBS = {"order_items": {"bought": "purchase", "drop": "drop"}, "stock": {a: a for a in ACTIONS}}


def upc_key(code):
    """The key an item is filed under: UPC-A for an EAN-13 that is one, the code itself otherwise."""
    code = str(code).strip()
    return code[1:] if len(code) == 13 and code.isdigit() and code[0] == "0" else code


def is_item(code):
    """Retail codes only (EAN-8, UPC-A, EAN-13, ITF-14): the QR code on the same can is not a second item."""
    return code.isdigit() and len(code) in (8, 12, 13, 14)


def _when(at):
    """Sort key for an ISO instant ("…:06Z" and "…:06.5Z" do not sort as text)."""
    try:
        return datetime.datetime.fromisoformat(str(at).replace("Z", "+00:00")).timestamp()
    except ValueError:
        return 0.0


def _qty(v, default=1):
    try:
        return max(0, int(v))
    except (TypeError, ValueError):
        return default


def fold(events):
    """{id: [at, action, qty]} -> the item's state. Pure: the same events always give the same record."""
    qty, known, last = 0, False, None
    want = []  # ids of the wants not yet answered by a purchase or a drop
    wanted_at = None
    for eid, (at, act, q) in sorted(events.items(), key=lambda e: (_when(e[1][0]), e[0])):
        if act == "purchase":
            qty += q
            want = []
        elif act == "drop":
            want = []
        elif act == "consume":
            qty = max(0, qty - q) if known else qty - q
        elif act == "count":
            qty, known = q, True
        elif act in ("out", "want"):
            if act == "out":
                qty, known = 0, True
            want.append(eid)
            wanted_at = at
        if act != "want":
            last = (at, act)
    return {
        "qty": qty, "known": known, "want": len(want),
        "want_photos": sorted(e for e in want if not e.startswith("log:")),
        "last_wanted_at": wanted_at if want else None,
        "last_action": last[1] if last else None, "last_at": last[0] if last else None,
    }


def product(upc, sz):
    """Name/brand/size for a UPC via Open Food Facts, cached forever in the `products` namespace."""
    cached = sz.get_record("products", upc)
    if cached is not None:
        return cached
    info = {}
    if LOOKUP:
        try:
            url = f"https://world.openfoodfacts.org/api/v2/product/{upc.zfill(13) if upc.isdigit() else upc}.json?fields=product_name,brands,quantity"
            req = urllib.request.Request(url, headers={"User-Agent": "snapz-pantry-orders/1.0"})
            with urllib.request.urlopen(req, timeout=8) as r:
                p = json.load(r).get("product") or {}
            info = {"name": p.get("product_name") or None, "brand": p.get("brands") or None, "size": p.get("quantity") or None}
        except urllib.error.HTTPError as e:
            if e.code != 404:  # 404 = they do not know it: cache that. Anything else: ask again next time.
                print(f"lookup {upc} failed: {e}")
                return {}
        except Exception as e:  # lookup is best-effort; an unnamed item is still an item
            print(f"lookup {upc} failed: {e}")
            return {}
        sz.put_record("products", upc, info)  # cache misses too ({}), so unknown UPCs aren't re-fetched
    return info


def _hint(meta):
    """What the photo's other transforms called the thing, for items the lookup does not know."""
    for v in ((meta.get("expiry") or {}).get("product"), meta.get("fullness_of")):
        if isinstance(v, str) and v.strip():
            return v.strip()
    return None


def _apply(sz, upc, eid, event, hint=None):
    """Set (or with event=None remove) one event of an item; returns the (key, value) for the `stock` sink."""
    rec = sz.get_record("stock", upc)
    if rec is None and event is None:
        return None
    events = dict((rec or {}).get("events") or {})
    if event is None:
        events.pop(eid, None)
    else:
        events[eid] = event
    if not events:
        return upc, None
    hint = hint or (rec or {}).get("hint")
    out = {"upc": upc, "name": product(upc, sz).get("name") or hint, **fold(events), "events": events}
    if hint:
        out["hint"] = hint
    return upc, out


# No collection= filter on purpose: a scan moved OUT of the pantry must be seen to be retracted.
@transform("photos", consumer="pantry-scans", sink="stock")
def scans(photo, sz):
    meta = photo.get("meta") or {}
    action = meta.get("action")
    live = photo["collection"] == PANTRY and not photo.get("deleted_at") and action in (None, "") + ACTIONS
    event = [photo["taken_at"], action or "want", _qty(meta.get("qty"))] if live else None
    for upc in dict.fromkeys(upc_key(b) for b in photo["barcodes"] if is_item(str(b).strip())):
        pair = _apply(sz, upc, photo["token"], event, _hint(meta))
        if pair:
            yield pair


@transform("records", consumer="pantry-taps", sink="stock", ns="action_log")
def taps(entry, sz):
    v = entry.get("v") or {}
    verb = LOG_VERBS.get(v.get("ns"), {}).get(v.get("action"))
    if not verb or not v.get("k"):
        return None
    event = None if entry.get("deleted_at") else [v.get("at") or entry["updated_at"], verb, _qty(v.get("qty"))]
    return _apply(sz, upc_key(v["k"]), "log:" + entry["k"], event)


@transform("records", consumer="pantry-orders", sink="order_items", ns="stock")
def order_items(entry, sz):
    s = entry.get("v") or {}
    upc = entry["k"]
    if entry.get("deleted_at") or not s.get("want"):
        return upc, None
    info = product(upc, sz)
    item = {
        "upc": upc,
        "name": info.get("name") or s.get("hint"),
        "brand": info.get("brand"),
        "size": info.get("size"),
        "qty": s["want"],
        "photos": s.get("want_photos") or [],
        "last_scanned_at": s.get("last_wanted_at"),
    }
    if s.get("known"):
        item["have"] = s.get("qty")
    return upc, item


if __name__ == "__main__":
    import sys

    from snapz import Snapz, SnapzError
    if "--dry-run" not in sys.argv:
        try:
            sz = Snapz()
            sz.set_actions(PANTRY, ACTION_SET)
            for ns, decl in RECORD_ACTIONS.items():
                sz.set_record_actions(ns, **decl)
        except SnapzError as e:  # no pantry in this vault yet (404) or a read-only token (403): still worth running
            print(f"could not register the pantry action sets: {e}", file=sys.stderr)
    run()
