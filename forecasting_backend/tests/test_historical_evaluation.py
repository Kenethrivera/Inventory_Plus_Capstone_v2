"""Regression cases for the isolated historical-evaluation core.

All dates/quantities below are synthetic fixtures, not client results.
"""
from dataclasses import replace
from datetime import date, timedelta
from decimal import Decimal
import unittest
from typing import cast

from app.api.contracts import ForecastDataAdapter
from app.api.historical_evaluation import (
    SalesDay, evaluate_frozen_forecast, freeze_historical_forecast, summarize_by_unit,
)
from app.api.service import ForecastAnalysisService
from app.forecasting.models import DataProvenance, ForecastProduct


class HistoricalEvaluationTests(unittest.TestCase):
    def setUp(self):
        self.product = ForecastProduct("fixture-location", "fixture-product", "Synthetic", "pcs")
        self.cutoff = date(2024, 10, 26)
        # Construction uses the production-configured executor. No adapter or
        # database methods are called by the new domain layer.
        self.executor = ForecastAnalysisService(cast(ForecastDataAdapter, object()))._forecast_executor
        self.training = [self.row(self.cutoff - timedelta(days=13-i), 10) for i in range(14)]
        self.actual = [self.row(self.cutoff + timedelta(days=i+1), 8 if i % 2 == 0 else 12)
                       for i in range(28)]

    def row(self, day, quantity):
        return SalesDay(day, self.product.location_id, self.product.product_id,
                        self.product.unit, Decimal(quantity), int(quantity > 0),
                        "synthetic-coverage-fixture", "in_stock", "synthetic-stock-fixture")

    def freeze(self, rows=None, model="blend"):
        return freeze_historical_forecast(product=self.product, training_end=self.cutoff,
                    training_rows=self.training if rows is None else rows,
                    executor=self.executor, provenance=DataProvenance.SYNTHETIC,
                    requested_model=model)

    def evaluate(self, snapshot, rows=None):
        return evaluate_frozen_forecast(snapshot=snapshot,
                    actual_rows=self.actual if rows is None else rows,
                    actual_provenance=DataProvenance.SYNTHETIC)

    def test_existing_cold_start_and_accuracy(self):
        snapshot = self.freeze()
        self.assertEqual(snapshot.actual_model, "mean28_fallback")
        self.assertTrue(snapshot.cold_start)
        self.assertEqual(snapshot.predictions, (Decimal(10),) * 28)
        self.assertEqual(snapshot.period_start, date(2024, 10, 27))
        self.assertEqual(snapshot.period_end, date(2024, 11, 23))
        result = self.evaluate(snapshot)
        for metric in (result.first_14_days, result.full_28_days):
            self.assertEqual(metric.daily_wape, Decimal(20))
            self.assertEqual(metric.cumulative_wape, Decimal(0))
            self.assertEqual(metric.signed_bias, Decimal(0))
        self.assertEqual(result.snapshot_digest, snapshot.snapshot_digest)

    def test_all_requested_models_keep_actual_fallback_label(self):
        for model in ("mean28", "lightgbm", "blend", "seasonal_experimental"):
            with self.subTest(model=model):
                snapshot = self.freeze(model=model)
                self.assertEqual(snapshot.requested_model, model)
                self.assertEqual(snapshot.actual_model,
                                 "mean28" if model == "mean28" else "mean28_fallback")
                self.assertEqual(snapshot.predictions, (Decimal(10),) * 28)

    def test_reject_missing_training_and_future_leakage(self):
        with self.assertRaisesRegex(ValueError, "Incomplete training coverage"):
            self.freeze(self.training[:-1])
        with self.assertRaisesRegex(ValueError, "outside the requested date window"):
            self.freeze(self.training + self.actual[:1])

    def test_verified_zero_and_stockout_are_different(self):
        zero = self.row(self.training[0].business_date, 0)
        snapshot = self.freeze([zero, *self.training[1:]])
        self.assertEqual(snapshot.predictions[0], Decimal(130)/Decimal(14))
        censored = replace(zero, availability="stockout")
        snapshot = self.freeze([censored, *self.training[1:]])
        self.assertEqual(snapshot.predictions[0], Decimal(10))
        self.assertEqual(snapshot.history_sample_days, 13)
        self.assertEqual(snapshot.training_stockout_days, 1)
        with self.assertRaisesRegex(ValueError, "No uncensored training days"):
            self.freeze([replace(row, availability="stockout") for row in self.training])

    def test_incomplete_evaluation_cannot_turn_into_zero(self):
        snapshot = self.freeze()
        result = self.evaluate(snapshot, self.actual[:14])
        self.assertEqual(result.first_14_days.status, "completed_evaluable")
        self.assertEqual(result.full_28_days.status, "incomplete_verified_coverage")
        self.assertIsNone(result.full_28_days.daily_wape)
        self.assertEqual(len(result.full_28_days.missing_dates), 14)

    def test_zero_actual_is_undefined(self):
        snapshot = self.freeze()
        result = self.evaluate(snapshot, [self.row(row.business_date, 0) for row in self.actual])
        self.assertEqual(result.full_28_days.status, "completed_zero_sales")
        self.assertIsNone(result.full_28_days.daily_wape)
        self.assertIsNone(result.full_28_days.cumulative_wape)
        self.assertIsNone(result.full_28_days.signed_bias)
        summary = summarize_by_unit([result], horizon_days=28, active_only=True)[0]
        self.assertEqual(summary["zero_sales_count"], 1)
        self.assertEqual(summary["included_count"], 0)
        self.assertIsNone(summary["daily_wape"])

    def test_reject_mixed_scope_provenance_and_duplicate_days(self):
        with self.assertRaisesRegex(ValueError, "outside the forecast"):
            self.freeze([replace(self.training[0], product_id="wrong"), *self.training[1:]])
        with self.assertRaisesRegex(ValueError, "Duplicate sales day"):
            self.freeze([*self.training, self.training[0]])
        with self.assertRaisesRegex(ValueError, "provenance"):
            evaluate_frozen_forecast(snapshot=self.freeze(), actual_rows=self.actual,
                                     actual_provenance=DataProvenance.REAL)


if __name__ == "__main__":
    unittest.main()
