import 'package:flutter/services.dart' show rootBundle;
import 'package:pdf/widgets.dart' as pw;

/// Unicode font theme for report PDFs.
///
/// The pdf package's built-in Helvetica can't draw characters such as the
/// em dash in product names ("Lacquer Thinner — 4 Liters"), which printed
/// as a box. Libre Franklin is already bundled for the QR label PDFs.
class ReportFonts {
  ReportFonts._();

  static Future<pw.ThemeData>? _theme;

  static Future<pw.ThemeData> theme() => _theme ??= _load();

  static Future<pw.ThemeData> _load() async {
    try {
      final regular = pw.Font.ttf(
        await rootBundle.load('assets/fonts/LibreFranklin-Regular.ttf'),
      );
      final bold = pw.Font.ttf(
        await rootBundle.load('assets/fonts/LibreFranklin-Bold.ttf'),
      );
      return pw.ThemeData.withFont(base: regular, bold: bold);
    } catch (_) {
      _theme = null; // allow a retry on the next report
      rethrow;
    }
  }
}
