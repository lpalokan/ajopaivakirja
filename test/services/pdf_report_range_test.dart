import 'package:flutter_test/flutter_test.dart';
import 'package:kilometrikorvaus/services/pdf_report_service.dart';

void main() {
  group('defaultPdfReportRange', () {
    test('a previous month ending on a weekday starts on that day', () {
      // 30.9.2026 is a Wednesday.
      final r = defaultPdfReportRange(DateTime(2026, 10, 15));
      expect(r.start, DateTime(2026, 9, 30));
      expect(r.end, DateTime(2026, 10, 31));
    });

    test('a previous month ending on Saturday starts on the Friday', () {
      // 31.10.2026 is a Saturday.
      final r = defaultPdfReportRange(DateTime(2026, 11, 29));
      expect(r.start, DateTime(2026, 10, 30));
      expect(r.end, DateTime(2026, 11, 30));
    });

    test('a previous month ending on Sunday starts on the Friday', () {
      // 31.5.2026 is a Sunday.
      final r = defaultPdfReportRange(DateTime(2026, 6, 1));
      expect(r.start, DateTime(2026, 5, 29));
      expect(r.end, DateTime(2026, 6, 30));
    });

    test('January reaches back into December of the previous year', () {
      // 31.12.2027 is a Friday.
      final r = defaultPdfReportRange(DateTime(2028, 1, 10));
      expect(r.start, DateTime(2027, 12, 31));
      expect(r.end, DateTime(2028, 1, 31));
    });

    test('a leap-year February ends on the 29th', () {
      final r = defaultPdfReportRange(DateTime(2028, 2, 3));
      expect(r.end, DateTime(2028, 2, 29));
    });
  });
}
