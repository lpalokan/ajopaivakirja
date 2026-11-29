import 'package:flutter_test/flutter_test.dart';
import '../../support/harness.dart';

/// Usage: Then the PDF export starts on the last working day of last month
Future<void> thePdfExportStartsOnTheLastWorkingDayOfLastMonth(
  WidgetTester tester,
) async {
  await expectPdfExportStartsOnLastWorkingDayOfLastMonth(tester);
}
