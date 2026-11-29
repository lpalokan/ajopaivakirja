import 'package:flutter_test/flutter_test.dart';
import '../../support/harness.dart';

/// Usage: Then the car reminder knows I have left today
Future<void> theCarReminderKnowsIHaveLeftToday(WidgetTester tester) async {
  expectMirroredDepartedToday(true);
}
