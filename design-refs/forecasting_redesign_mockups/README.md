# Forecasting redesign mockups

Open `index.html` in a browser. The switcher at the top compares three interactive page layouts:

| Concept | First screen | Best fit |
| --- | --- | --- |
| A · Action board | Immediate purchase priorities with quantities and reasons | Default recommendation |
| B · Month planner | Purchase timing by week | Owners who plan orders on a calendar |
| C · Product matrix | All products and decisions in one table | High volume catalog review |

The mockups include the proposed `What to restock`, `All products`, and `Decisions & receipts` tabs, a product decision drawer, filters, and an optional `Advanced` drawer for charts, accuracy, model details, coverage, and jobs. Controls are interactive as a design demonstration. They do not call the application API or save decisions.

All quantities, stock values, demand, product names, and January planning dates are illustrative. The current production UI has 7 and 28 day windows and the existing restock API returns a ranked page; a true calendar month view, complete storewide list, and explicit purchase timing need product and backend work. Missing or outdated forecasts should remain visibly marked as `Review first`, without a suggested purchase quantity.

The repository's current forecasting implementation is in `lib/ui/forecasting_page.dart`. This design exercise does not modify it.
