import 'package:flutter_test/flutter_test.dart';
import '../../support/harness.dart';

/// Usage: When I open the PDF export
Future<void> iOpenThePdfExport(WidgetTester tester) async {
  await openPdfExport(tester);
}
