import 'package:flutter_test/flutter_test.dart';
import '../../support/harness.dart';

/// Usage: Then the PDF export ends on the last day of this month
Future<void> thePdfExportEndsOnTheLastDayOfThisMonth(
  WidgetTester tester,
) async {
  await expectPdfExportEndsOnLastDayOfThisMonth(tester);
}
