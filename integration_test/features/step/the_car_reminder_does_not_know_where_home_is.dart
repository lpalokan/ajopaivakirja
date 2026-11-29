import 'package:flutter_test/flutter_test.dart';
import '../../support/harness.dart';

/// Usage: Then the car reminder does not know where home is
Future<void> theCarReminderDoesNotKnowWhereHomeIs(WidgetTester tester) async {
  expectMirroredHome(null, null);
}
