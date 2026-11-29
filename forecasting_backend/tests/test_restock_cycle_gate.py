from __future__ import annotations

from datetime import datetime, timedelta, timezone
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from app.api.adapters import SupabaseForecastAdapter
from app.api.contracts import SessionProfile
from app.api.restock_cycles import load_restock_cycles
from app.api.restock_priorities import StoreRestockPriorityReader

NOW = datetime(2026, 11, 29, tzinfo=timezone.utc)
PROFILE = SessionProfile(profile_id="1", role="admin", location_id="store-1", name="Admin")
PRODUCT = "product-00"


class _Snapshots:
    def overview(self, **kwargs):
        return {"items": [{
            "status": "completed", "job": {}, "snapshot": {},
            "product": {"product_id": PRODUCT, "location_id": "store-1",
                        "name": "Paint", "sku": "SKU-0", "category": "Paint",
                        "unit": "piece"},
        }], "total_count": 1, "page_count": 1}

    def product(self, **kwargs):
        return {"items": [{"status": "completed", "snapshot": {},
                           "product": {"location_id": kwargs["location_id"],
                                       "product_id": kwargs["product_id"]}}]}


class _AdapterWithoutCycles:
    def load_operational_context(self, **kwargs):
        return SimpleNamespace(product_id=kwargs["product_id"])


class _Adapter(_AdapterWithoutCycles):
    def __init__(self, cycles=None, error: Exception | None = None) -> None:
        self.cycles = cycles or {}
        self.error = error
        self.calls = 0

    def load_restock_cycles(self, session_token):
        self.calls += 1
        if self.error is not None:
            raise self.error
        return self.cycles


def _dates(gap_days: float) -> list[datetime]:
    return [NOW - timedelta(days=gap_days * index) for index in range(3)]


def _analysis(*, available: float, predicted: float = 56.0,
              status: str = "recommend_order", quantity: int = 40) -> dict:
    # 56 units / 28 days = 2 units per day.
    return {
        "recommendation": {
            "forecast_basis": {"model": "lightgbm"},
            "status": status,
            "suggested_quantity": {"inventory_units": quantity},
            "reorder_alert": {"at_or_below_reorder_point": True},
            "inventory_position": available, "reorder_point": 30,
            "target_inventory": 60,
        },
        "preliminary_restocking_insight": {
            "predicted_demand": predicted, "available_inventory": available,
        },
    }


def _run(adapter, analysis) -> tuple[dict, dict]:
    reader = StoreRestockPriorityReader(snapshots=_Snapshots(), adapter=adapter,
                                        service=object())
    with patch("app.api.restock_priorities.current_stock_analysis",
               return_value=analysis):
        page = reader.page(profile=PROFILE, session_token="token", now=NOW,
                           page=1, page_size=10, unit=None, category=None,
                           product_id=None, search=None)
    rows = reader._cache[next(iter(reader._cache))][1]
    return page, rows[0]


class RestockCycleGateTests(unittest.TestCase):
    def test_above_cycle_reorder_point_is_not_actionable(self):
        # 7-day cycle * 2/day = 14; 20 available is above it.
        adapter = _Adapter({PRODUCT: _dates(7)})
        page, row = _run(adapter, _analysis(available=20))
        self.assertEqual(page["total_count"], 0)
        self.assertEqual(page["items"], [])
        self.assertEqual(row["status"], "sufficient_inventory")
        self.assertEqual(row["restock_gate"], "above_cycle_reorder_point")
        self.assertEqual(row["restock_cycle_days"], "7.00")
        self.assertEqual(row["cycle_reorder_point"], "14.0000")
        self.assertEqual(adapter.calls, 1)

    def test_at_or_below_cycle_reorder_point_keeps_engine_result(self):
        for available in (14, 5):
            with self.subTest(available=available):
                page, row = _run(_Adapter({PRODUCT: _dates(7)}),
                                 _analysis(available=available))
                self.assertEqual(page["total_count"], 1)
                item = page["items"][0]
                self.assertEqual(item["status"], "recommend_order")
                self.assertEqual(item["suggested_quantity"], 40)
                self.assertEqual(item["restock_gate"], "at_or_below_cycle_reorder_point")
                # Top-level keys the Flutter parser requires are still present.
                for key in ("source_model", "scope", "view", "page", "page_size",
                            "total_products", "total_count", "current_count",
                            "page_count", "missing_count", "stale_count",
                            "unavailable_count", "unavailable_items",
                            "active_count", "items"):
                    self.assertIn(key, page)

    def test_cycle_longer_than_forecast_horizon_is_capped_at_28_days(self):
        # 60-day gaps -> capped to 28 days -> point = 56 (whole forecast).
        _, row = _run(_Adapter({PRODUCT: _dates(60)}), _analysis(available=50))
        self.assertEqual(row["restock_cycle_days"], "28.00")
        self.assertEqual(row["cycle_reorder_point"], "56.0000")
        self.assertEqual(row["status"], "recommend_order")
        _, row = _run(_Adapter({PRODUCT: _dates(60)}), _analysis(available=57))
        self.assertEqual(row["status"], "sufficient_inventory")

    def test_cycle_shorter_than_one_day_is_floored(self):
        _, row = _run(_Adapter({PRODUCT: _dates(0.1)}), _analysis(available=5))
        self.assertEqual(row["restock_cycle_days"], "1.00")
        self.assertEqual(row["status"], "sufficient_inventory")

    def test_fewer_than_three_restocks_keeps_engine_result(self):
        for cycles in ({}, {PRODUCT: _dates(7)[:2]}):
            with self.subTest(cycles=cycles):
                page, row = _run(_Adapter(cycles), _analysis(available=500))
                self.assertEqual(row["status"], "recommend_order")
                self.assertEqual(row["suggested_quantity"], 40)
                self.assertIsNone(row["cycle_reorder_point"])
                self.assertEqual(row["restock_gate"], "insufficient_restock_history")
                self.assertEqual(page["total_count"], 1)

    def test_adapter_without_method_keeps_engine_result(self):
        page, row = _run(_AdapterWithoutCycles(), _analysis(available=500))
        self.assertEqual(row["status"], "recommend_order")
        self.assertEqual(row["restock_gate"], "restock_cycles_unavailable")
        self.assertEqual(page["total_count"], 1)

    def test_failing_cycle_read_keeps_engine_result(self):
        page, row = _run(_Adapter(error=RuntimeError("function missing")),
                         _analysis(available=500))
        self.assertEqual(row["status"], "recommend_order")
        self.assertEqual(row["restock_gate"], "restock_cycles_unavailable")
        self.assertEqual(page["unavailable_count"], 0)

    def test_missing_preliminary_insight_keeps_engine_result(self):
        analysis = _analysis(available=500)
        del analysis["preliminary_restocking_insight"]
        _, row = _run(_Adapter({PRODUCT: _dates(7)}), analysis)
        self.assertEqual(row["status"], "recommend_order")
        self.assertEqual(row["restock_gate"], "forecast_inputs_unavailable")

    def test_engine_sufficient_is_never_promoted(self):
        _, row = _run(_Adapter({PRODUCT: _dates(7)}),
                      _analysis(available=1, status="sufficient_inventory", quantity=0))
        self.assertEqual(row["status"], "sufficient_inventory")
        self.assertEqual(row["suggested_quantity"], 0)


class _Client:
    def __init__(self) -> None:
        self.calls = []

    def call_rpc_rows(self, name, params):
        self.calls.append((name, dict(params)))
        return [
            {"product_id": PRODUCT, "restock_dates": [
                (NOW - timedelta(days=14)).isoformat(),
                (NOW - timedelta(days=7)).isoformat().replace("+00:00", "Z"),
                NOW.isoformat()]},
            {"product_id": "", "restock_dates": []},
        ]


class LoadRestockCyclesTests(unittest.TestCase):
    def test_supabase_adapter_reads_rpc_once_and_parses_rows(self):
        adapter = SupabaseForecastAdapter.__new__(SupabaseForecastAdapter)
        adapter._client = _Client()
        cycles = load_restock_cycles(adapter, "token")
        self.assertEqual(adapter._client.calls,
                         [("forecast_restock_cycles_v1", {"p_session_token": "token"})])
        self.assertEqual(list(cycles), [PRODUCT])
        self.assertEqual(cycles[PRODUCT][-1], NOW)
        self.assertTrue(all(value.tzinfo is not None for value in cycles[PRODUCT]))

    def test_gate_runs_end_to_end_through_supabase_client(self):
        adapter = SupabaseForecastAdapter.__new__(SupabaseForecastAdapter)
        adapter._client = _Client()
        adapter.load_operational_context = (
            lambda **kwargs: SimpleNamespace(product_id=kwargs["product_id"]))
        _, row = _run(adapter, _analysis(available=20))
        self.assertEqual(row["status"], "sufficient_inventory")
        self.assertEqual(row["restock_cycle_days"], "7.00")

    def test_adapter_without_client_returns_none(self):
        self.assertIsNone(load_restock_cycles(_AdapterWithoutCycles(), "token"))

    def test_adapters_file_is_not_modified_by_the_gate(self):
        # adapters.py feeds the forecast implementation digest shared with the
        # Azure worker; the gate must live outside it.
        self.assertFalse(hasattr(SupabaseForecastAdapter, "load_restock_cycles"))


if __name__ == "__main__":
    unittest.main()
