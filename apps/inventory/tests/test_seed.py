from unittest import TestCase

from app.store import SEED, MemoryStore


class SeedTests(TestCase):
    def test_seeded_stock_can_be_reserved_without_changing_defaults(self):
        originals = {"sku-1001": 40, "sku-1002": 25, "sku-1003": 100, "sku-1004": 15, "sku-1005": 60, "sku-1006": 8}
        snapshot = SEED.copy()
        store = MemoryStore()
        self.assertEqual({sku: store.available(sku) for sku in originals}, originals)
        self.assertEqual(len(SEED), 39)
        for sku, quantity in snapshot.items():
            with self.subTest(sku=sku):
                self.assertGreater(quantity, 0)
                self.assertEqual(store.available(sku), quantity)
                store.reserve(f"test-{sku}", [(sku, 1)])
                self.assertEqual(store.available(sku), quantity - 1)
        self.assertEqual(SEED, snapshot)
