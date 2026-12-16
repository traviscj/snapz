#!/usr/bin/env python3
"""python3 scripts/test_nutrition.py — the milk check and the record composition, no server needed."""
import os
import sys
import unittest

os.environ.setdefault("SNAPZ_TOKEN", "unused")
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from dairy import milk_scan  # noqa: E402
from nutrition import compose, is_item  # noqa: E402


class MilkScan(unittest.TestCase):
    def status(self, text, **kw):
        return milk_scan(text, **kw)["milk"]

    def test_contains(self):
        for text in [
            "Sugar, cocoa butter, whole milk powder, soy lecithin",
            "Enriched flour, WHEY, salt",
            "water, sodium caseinate (a milk derivative), palm oil",
            "Potatoes, vegetable oil, lactose, salt",
            "Pasteurized cream, salt",
            "wheat flour, butter (cream, salt), eggs",
            "corn, cheddar cheese (cultured milk, salt, enzymes)",
            "tomatoes, nonfat yogurt, garlic",
            "sugar, milkfat, vanilla",
            "rice, ghee, cumin",
            "oats, honey. Contains: Milk, Wheat.",
            "farine de blé, beurre, sucre",
            "almond milk (water, almonds), skim milk",
        ]:
            self.assertEqual(self.status(text), "contains", text)

    def test_not_dairy(self):
        for text in [
            "Sugar, cocoa butter, cocoa mass, soy lecithin, vanilla",
            "Coconut milk, water, guar gum",
            "Roasted peanuts, peanut butter, salt",
            "Oat milk (water, oats), sunflower oil, sea salt",
            "wheat flour, cream of tartar, baking soda",
            "water, lactic acid, sodium lactate, calcium stearoyl lactylate",
            "butternut squash, olive oil, salt",
            "almonds, shea butter, coconut cream",
            "Non-dairy creamer (corn syrup solids, palm oil)",
        ]:
            r = milk_scan(text)
            self.assertEqual(r["milk"], "none listed", f"{text} -> {r}")

    def test_may_contain(self):
        self.assertEqual(self.status("Sugar, cocoa butter. May contain milk and tree nuts."), "may contain")
        self.assertEqual(self.status("oats, salt; manufactured on equipment shared with milk, soy"), "may contain")
        # an ingredient outranks a warning
        self.assertEqual(self.status("whey, sugar. May contain milk."), "contains")

    def test_declared(self):
        self.assertEqual(self.status("sugar, natural flavor", allergens=["milk"]), "contains")
        self.assertEqual(self.status("sugar, natural flavor", traces=["milk", "nuts"]), "may contain")
        self.assertEqual(self.status("", allergens=["milk"]), "contains")

    def test_unknown(self):
        self.assertEqual(self.status(""), "unknown")
        self.assertEqual(self.status(None), "unknown")


class Codes(unittest.TestCase):
    def test_items(self):
        self.assertTrue(is_item("0846659000455") and is_item("846659000455"))
        for code in ("9780138176396", "9771234567003", "alaninu.com", "12345"):
            self.assertFalse(is_item(code), code)


class Compose(unittest.TestCase):
    OFF = {"name": "Bagels", "per": "100g", "kcal": 270.0, "sugars_g": 5.0, "ingredients": "wheat flour, water, sugar"}

    def test_off_only(self):
        r = compose("1", self.OFF, None)
        self.assertEqual((r["milk"], r["from"], r["kcal"], r["badges"][0]["level"]), ("none listed", "off", 270.0, "ok"))

    def test_label_wins_and_numbers_are_not_mixed(self):
        label = {"per": "serving", "serving": "1 bagel (95g)", "kcal": 260.0, "ingredients": "wheat flour, whey, sugar", "photo": "tok"}
        r = compose("1", self.OFF, label)
        self.assertEqual((r["milk"], r["from"], r["kcal"], r["per"]), ("contains", "label", 260.0, "serving"))
        self.assertNotIn("sugars_g", r)  # the label did not give it; the per-100g figure must not sit beside a per-serving one
        self.assertEqual(r["badges"], [{"text": "MILK", "level": "bad"}])

    def test_label_with_ingredients_only_keeps_database_numbers(self):
        r = compose("1", self.OFF, {"ingredients": "flour, butter", "photo": "tok"})
        self.assertEqual((r["milk"], r["kcal"], r["per"]), ("contains", 270.0, "100g"))

    def test_incomplete_label_cannot_clear(self):
        self.assertEqual(compose("1", {}, {"ingredients": "flour, sugar", "photo": "t"})["milk"], "unknown")
        self.assertEqual(compose("1", {}, {"ingredients": "flour, sugar", "complete": True, "photo": "t"})["milk"], "none listed")
        self.assertEqual(compose("1", {}, {"ingredients": "flour, whey", "photo": "t"})["milk"], "contains")

    def test_nothing_known(self):
        r = compose("1", {}, None)
        self.assertEqual((r["milk"], r["badges"], r["off"]), ("unknown", [], {}))
        self.assertNotIn("off", compose("1", None, {"ingredients": "x", "photo": "t"}))  # lookup failed: retried later


if __name__ == "__main__":
    unittest.main()
