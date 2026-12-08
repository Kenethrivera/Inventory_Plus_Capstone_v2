from __future__ import annotations

import logging
from typing import Any

import httpx

from .contracts import DataUnavailableError

_logger = logging.getLogger("inventory_plus.forecasting.snapshots")
_LOCATION1_SIMULATION_ID = "5720f8c6-63e4-4422-924c-f12e096dcebb"


class ForecastSnapshotReadRepository:
    """Server-only, bounded reads from immutable execution result bundles."""

    def __init__(
        self,
        *,
        url: str,
        secret_key: str,
        timeout_seconds: float,
        client: httpx.Client | None = None,
    ) -> None:
        if not secret_key or secret_key.startswith("sb_publishable_"):
            raise RuntimeError("Snapshot reads require a server-only Supabase secret")
        self._url = url.rstrip("/")
        self._headers = {
            "apikey": secret_key,
            "Content-Type": "application/json",
            "Accept-Profile": "public",
            "Content-Profile": "public",
        }
        if not secret_key.startswith("sb_secret_"):
            self._headers["Authorization"] = f"Bearer {secret_key}"
        self._client = client or httpx.Client(timeout=timeout_seconds)

    def close(self) -> None:
        self._client.close()

    def overview(
        self,
        *,
        location_id: str,
        model_key: str,
        page: int,
        page_size: int,
        unit: str | None = None,
        search: str | None = None,
        category: str | None = None,
        product_id: str | None = None,
    ) -> dict[str, Any]:
        payload = {
            "p_location_id": location_id,
            "p_product_id": None,
            "p_model_key": model_key,
            "p_page": page,
            "p_page_size": page_size,
            "p_unit": unit,
            "p_search": search,
            "p_include_bundle": False,
        }
        payload.update(p_scope_category=category, p_scope_product_id=product_id)
        return self._rpc(payload, function="forecast_snapshot_page_v2")

    def history_coverage(self, *, location_id: str, model_key: str,
                         unit: str | None = None, search: str | None = None,
                         category: str | None = None, product_id: str | None = None) -> dict[str, Any]:
        if location_id == _LOCATION1_SIMULATION_ID:
            evidence = self._simulation_history_rows(
                location_id=location_id, model_key=model_key, unit=unit,
                search=search, category=category, product_id=product_id)
            items = evidence["items"]
            return {key: value for key, value in evidence.items() if key != "items"} | {
                state: sum(item["state"] == state for item in items)
                for state in ("no_sales", "limited", "sufficient", "not_evaluated")
            }
        try:
            response = self._client.post(
                f"{self._url}/rest/v1/rpc/forecast_history_coverage_v2",
                headers=self._headers,
                json={"p_location_id": location_id, "p_model_key": model_key,
                      "p_unit": unit, "p_search": search,
                      "p_category": category, "p_product_id": product_id},
            )
            response.raise_for_status()
            value = response.json()
            if not isinstance(value, dict):
                raise ValueError("invalid coverage")
            return value
        except (httpx.HTTPError, ValueError) as error:
            raise DataUnavailableError("Sales history coverage is unavailable") from error

    def history_breakdown(self, *, location_id: str, model_key: str,
                          state: str, page: int, page_size: int,
                          unit: str | None = None, search: str | None = None,
                          scope_search: str | None = None,
                          category: str | None = None,
                          product_id: str | None = None) -> dict[str, Any]:
        """Read one classified product page; the database owns classification."""
        if location_id == _LOCATION1_SIMULATION_ID:
            if state not in {"no_sales", "limited", "sufficient", "not_evaluated"} or not 1 <= page <= 10000 or not 1 <= page_size <= 50:
                raise ValueError("Invalid history breakdown page")
            evidence = self._simulation_history_rows(
                location_id=location_id, model_key=model_key, unit=unit,
                search=search, category=category, product_id=product_id,
                scope_search=scope_search)
            matching = [item for item in evidence["items"] if item["state"] == state]
            start = (page - 1) * page_size
            return {
                "available": True, "source": evidence["source"],
                "business_date": evidence["business_date"],
                "state": state, "page": page, "page_size": page_size,
                "total_count": len(matching),
                "page_count": (len(matching) + page_size - 1) // page_size,
                "items": matching[start:start + page_size],
            }
        try:
            response = self._client.post(
                f"{self._url}/rest/v1/rpc/forecast_history_breakdown_page_v1",
                headers=self._headers,
                json={"p_location_id": location_id, "p_model_key": model_key,
                      "p_unit": unit, "p_search": search,
                      "p_category": category, "p_product_id": product_id,
                      "p_state": state, "p_page": page,
                      "p_page_size": page_size,
                      "p_scope_search": scope_search},
            )
            response.raise_for_status()
            value = response.json()
            if not isinstance(value, dict) or not isinstance(value.get("items"), list):
                raise ValueError("invalid history breakdown")
            return value
        except (httpx.HTTPError, ValueError) as error:
            raise DataUnavailableError("Sales history breakdown is unavailable") from error

    def _simulation_history_rows(self, *, location_id: str, model_key: str,
                                 unit: str | None, search: str | None,
                                 category: str | None, product_id: str | None,
                                 scope_search: str | None = None) -> dict[str, Any]:
        if location_id != _LOCATION1_SIMULATION_ID:
            raise DataUnavailableError("Simulation history location mismatch")
        try:
            response = self._client.post(
                f"{self._url}/rest/v1/rpc/forecast_location1_history_rows_v1",
                headers=self._headers,
                json={"p_location_id": location_id, "p_model_key": model_key,
                      "p_unit": unit, "p_search": search,
                      "p_category": category, "p_product_id": product_id,
                      "p_scope_search": scope_search},
            )
            response.raise_for_status()
            value = response.json()
            if not isinstance(value, dict) or not isinstance(value.get("items"), list):
                raise ValueError("Invalid simulation history response")
            items = value["items"]
            if (value.get("total") != len(items) or len(items) > 2500 or
                    len({item.get("product_id") for item in items if isinstance(item, dict)}) != len(items) or
                    any(not isinstance(item, dict) or item.get("state") not in
                        {"no_sales", "limited", "sufficient", "not_evaluated"} for item in items)):
                raise ValueError("Incomplete simulation history response")
            return value
        except (httpx.HTTPError, ValueError, TypeError) as error:
            raise DataUnavailableError("Sales history coverage is unavailable") from error

    def product(
        self, *, location_id: str, product_id: str, model_key: str
    ) -> dict[str, Any]:
        return self._rpc({
            "p_location_id": location_id,
            "p_product_id": product_id,
            "p_model_key": model_key,
            "p_page": 1,
            "p_page_size": 1,
            "p_unit": None,
            "p_search": None,
            "p_include_bundle": True,
        })

    def monitoring_cycles(self, *, location_id: str, product_ids: list[str],
                          model_key: str) -> dict[str, Any]:
        if not 1 <= len(product_ids) <= 50 or len(set(product_ids)) != len(product_ids):
            raise DataUnavailableError("Monitoring scope is invalid")
        from app.simulation.business_clock import selected_business_date, EVALUATION_DATES, ALLOWED_PROJECT
        from datetime import timedelta
        from urllib.parse import urlparse
        origin = selected_business_date()
        payload = {"p_location_id": location_id, "p_product_ids": product_ids,
                   "p_model_key": model_key}
        if origin is not None:
            if urlparse(self._url).hostname != ALLOWED_PROJECT:
                raise DataUnavailableError("Simulation monitoring scope mismatch")
            payload["p_as_of_business_date"] = (origin if origin in EVALUATION_DATES else origin + timedelta(days=1)).isoformat()
        try:
            response = self._client.post(
                f"{self._url}/rest/v1/rpc/forecast_monitoring_cycle_page_v1",
                headers=self._headers,
                json=payload,
            )
            response.raise_for_status()
            value = response.json()
        except (httpx.HTTPError, ValueError) as error:
            raise DataUnavailableError("Monitoring cycles are unavailable") from error
        if not isinstance(value, dict) or not isinstance(value.get("items"), list):
            raise DataUnavailableError("Monitoring cycle response is invalid")
        requested = set(product_ids)
        seen: set[str] = set()
        for item in value["items"]:
            if (not isinstance(item, dict) or item.get("product_id") not in requested
                or item["product_id"] in seen or item.get("model_key") != model_key
                or not isinstance(item.get("points"), list)
                or len(item["points"]) != 28):
                raise DataUnavailableError("Monitoring cycle response is invalid")
            seen.add(item["product_id"])
        return value

    def verified_simulation_monitoring_sales(
        self, *, session_token: str, location_id: str, product_ids: list[str],
        start_date: str, end_date_exclusive: str,
    ) -> dict[str, dict[str, Any]]:
        """Read coverage-aware daily sales for the frozen first-location holdout."""
        from urllib.parse import urlparse
        from app.simulation.business_clock import ALLOWED_PROJECT, selected_business_date

        business_day = selected_business_date()
        if (urlparse(self._url).hostname != ALLOWED_PROJECT
            or business_day is None
            or business_day.isoformat() != "2025-09-11"
            or location_id != "5720f8c6-63e4-4422-924c-f12e096dcebb"
            or start_date != "2025-08-14"
            or end_date_exclusive != "2025-09-11"
            or not 1 <= len(product_ids) <= 50
            or len(set(product_ids)) != len(product_ids)):
            raise DataUnavailableError("Verified simulation monitoring scope is invalid")
        try:
            response = self._client.post(
                f"{self._url}/rest/v1/rpc/forecast_simulation_monitoring_sales_v1",
                headers=self._headers,
                json={"p_session_token": session_token, "p_location_id": location_id,
                      "p_product_ids": product_ids, "p_start": start_date,
                      "p_end": end_date_exclusive},
                timeout=45.0,
            )
            response.raise_for_status()
            value = response.json()
        except (httpx.HTTPError, ValueError) as error:
            raise DataUnavailableError("Verified simulation sales are unavailable") from error
        if (not isinstance(value, dict) or value.get("classification") != "simulation"
            or value.get("start_date") != start_date
            or value.get("end_date_exclusive") != end_date_exclusive
            or not isinstance(value.get("items"), list)
            or len(value["items"]) != len(product_ids)):
            raise DataUnavailableError("Verified simulation sales response is invalid")
        items = {str(item.get("product_id")): item for item in value["items"]
                 if isinstance(item, dict) and isinstance(item.get("rows"), list)}
        if set(items) != set(product_ids) or len(items) != len(product_ids):
            raise DataUnavailableError("Verified simulation sales response has the wrong scope")
        return items

    def saved_runs(self, *, location_id: str, product_id: str,
                   model_key: str | None, page: int, page_size: int,
                   result_id: str | None = None) -> dict[str, Any]:
        try:
            response = self._client.post(
                f"{self._url}/rest/v1/rpc/forecast_saved_result_page_v1",
                headers=self._headers,
                json={"p_location_id": location_id, "p_product_id": product_id,
                      "p_model_key": model_key, "p_page": page,
                      "p_page_size": page_size, "p_result_id": result_id},
            )
            response.raise_for_status()
            value = response.json()
        except (httpx.HTTPError, ValueError) as error:
            raise DataUnavailableError("Saved forecast history is unavailable") from error
        if not isinstance(value, dict) or not isinstance(value.get("items"), list):
            raise DataUnavailableError("Saved forecast history is invalid")
        for item in value["items"]:
            if (not isinstance(item, dict) or
                item.get("location_id") != location_id or
                item.get("product_id") != product_id or
                not isinstance(item.get("points"), list) or
                len(item["points"]) != 28):
                raise DataUnavailableError("Saved forecast history is invalid")
        return value

    def _rpc(self, payload: dict[str, Any], *, function: str = "forecast_snapshot_page_v1") -> dict[str, Any]:
        try:
            response = self._client.post(
                f"{self._url}/rest/v1/rpc/{function}",
                headers=self._headers,
                json=payload,
            )
        except (httpx.TimeoutException, httpx.NetworkError) as error:
            raise DataUnavailableError(
                "Forecast snapshot service is temporarily unavailable",
                stage="forecast_snapshot_rpc:network",
            ) from error
        if response.status_code >= 400:
            _logger.warning(
                "snapshot_read_rpc_failed status=%d category=upstream_http_error",
                response.status_code,
            )
            raise DataUnavailableError(
                "Forecast snapshot service is temporarily unavailable",
                stage=f"forecast_snapshot_rpc:http_{response.status_code}",
            )
        try:
            result = response.json()
        except (ValueError, TypeError) as error:
            raise DataUnavailableError(
                "Forecast snapshot service returned invalid data",
                stage="forecast_snapshot_rpc:invalid_json",
            ) from error
        if not isinstance(result, dict):
            raise DataUnavailableError(
                "Forecast snapshot service returned invalid data",
                stage="forecast_snapshot_rpc:invalid_shape",
            )
        self._validate_page(result)
        return result

    @staticmethod
    def _validate_page(result: dict[str, Any]) -> None:
        items = result.get("items")
        numeric_fields = ("page", "page_size", "total_count", "page_count")
        if (
            any(
                isinstance(result.get(field), bool)
                or not isinstance(result.get(field), int)
                for field in numeric_fields
            )
            or not isinstance(items, list)
        ):
            raise DataUnavailableError(
                "Forecast snapshot service returned invalid data",
                stage="forecast_snapshot_rpc:invalid_shape",
            )
        for item in items:
            if not isinstance(item, dict):
                raise DataUnavailableError(
                    "Forecast snapshot service returned invalid data",
                    stage="forecast_snapshot_rpc:invalid_item",
                )
            product = item.get("product")
            job = item.get("job")
            snapshot = item.get("snapshot")
            if (
                not isinstance(product, dict)
                or not isinstance(product.get("product_id"), str)
                or not isinstance(product.get("location_id"), str)
                or not isinstance(product.get("name"), str)
                or not isinstance(product.get("unit"), str)
                or not isinstance(job, dict)
                or snapshot is not None and not isinstance(snapshot, dict)
                or item.get("status") not in {
                    "completed",
                    "stale",
                    "queued",
                    "running",
                    "failed",
                    "superseded",
                    "cancelled",
                    "no_forecast",
                }
            ):
                raise DataUnavailableError(
                    "Forecast snapshot service returned invalid data",
                    stage="forecast_snapshot_rpc:invalid_item",
                )
