import 'package:flutter_test/flutter_test.dart';
import '../../support/harness.dart';

/// Usage: Then the car reminder knows home is at {60.17} {24.94}
Future<void> theCarReminderKnowsHomeIsAt(
  WidgetTester tester,
  double latitude,
  double longitude,
) async {
  expectMirroredHome(latitude, longitude);
}
