import 'package:flutter_test/flutter_test.dart';
import '../../support/harness.dart';

/// Usage: Then the car reminder does not think I have left today
Future<void> theCarReminderDoesNotThinkIHaveLeftToday(
  WidgetTester tester,
) async {
  expectMirroredDepartedToday(false);
}
