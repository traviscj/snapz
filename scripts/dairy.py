"""Does an ingredient list name milk? Plain word matching, no model, no network; importable anywhere.

    milk_scan("sugar, whey powder, cocoa butter")  ->  {"milk": "contains", "milk_hits": ["whey"]}

"none listed" means no milk word was found in the text given. It does not mean milk-free: the text
can be missing, cut off, misread or out of date.
"""
import re

# Things that say milk / butter / cream and are not dairy. Removed before matching.
_NOT_DAIRY = re.compile(
    r"\b(?:coconut|almond|oat|soy|soya|rice|cashew|hemp|pea|macadamia|hazelnut|flax|quinoa|walnut|pistachio|plant)[- ]?(?:milk|cream|butter|yogurt|yoghurt|cheese)s?\b"
    r"|\b(?:cocoa|cacao|peanut|nut|shea|sunflower(?: seed)?|seed|apple|pumpkin|mango|kokum|illipe|sal|sesame)[- ]butter\b"
    r"|\bmilk thistle\b|\bcream of tartar\b|\bbutter ?(?:beans?|lettuce|nut\w*)\b|\bcream soda\b"
    r"|\b(?:non|no)[- ]?dairy\b|\b(?:dairy|milk|lactose)[- ]free\b",
    re.I)

# Milk and what is made from it, as ingredient lists name it (English, plus the few French / Spanish /
# German words Open Food Facts text often carries).
_DAIRY = re.compile(
    r"\b(?:milk\w*|buttermilk\w*|butter(?:fat|oil)?|cream|creme|crème|ghee|chees\w+|curds?|whey\w*|casein\w*|lactose|lactalbumin\w*|lactoglobulin\w*"
    r"|lactoferrin|lactulose|yog(?:h)?urt\w*|kefir|custard|dairy|paneer|recaldent|half[- ](?:and|&)[- ]half"
    r"|lait|lactos[ée]rum|beurre|fromage|leche|queso|mantequilla|milch\w*|molke\w*|käse|sahne)\b",
    re.I)

# "May contain milk", "made on equipment shared with milk": a warning, not an ingredient.
_PRECAUTION = re.compile(
    r"(?:may contain|traces? of|(?:made|produced|manufactured|processed|packaged|packed) (?:in|on)|shared (?:equipment|facility|lines?)|peut contenir|puede contener|kann \w+ enthalten)[^.;\n]*",
    re.I)


def milk_scan(text, allergens=(), traces=()):
    """What an ingredient text says about milk: {"milk": status, "milk_hits": [words found]}.
    `allergens` / `traces` are declared lists (Open Food Facts tags, a label's CONTAINS line) and count too."""
    text = text if isinstance(text, str) else ""
    declared = any("milk" in str(a).lower() or "dairy" in str(a).lower() for a in allergens or ())
    traced = any("milk" in str(a).lower() or "dairy" in str(a).lower() for a in traces or ())
    clean = _NOT_DAIRY.sub(" ", text)
    warnings = " ".join(m.group(0) for m in _PRECAUTION.finditer(clean))
    body = _PRECAUTION.sub(" ", clean)
    hits = list(dict.fromkeys(m.group(0).lower() for m in _DAIRY.finditer(body)))
    maybe = list(dict.fromkeys(m.group(0).lower() for m in _DAIRY.finditer(warnings)))
    if hits or declared:
        return {"milk": "contains", "milk_hits": hits or ["declared allergen"]}
    if maybe or traced:
        return {"milk": "may contain", "milk_hits": maybe or ["declared trace"]}
    if text.strip():
        return {"milk": "none listed", "milk_hits": []}
    return {"milk": "unknown", "milk_hits": []}


BADGES = {
    "contains": {"text": "MILK", "level": "bad"},
    "may contain": {"text": "MILK?", "level": "warn"},
    "none listed": {"text": "no milk listed", "level": "ok"},
}

