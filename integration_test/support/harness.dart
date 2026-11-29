// Reusable engine for the Gherkin (bdd_widget_test) integration suite.
//
// Step definitions in integration_test/features/step/ are thin wrappers that
// delegate here. Keep all real test logic in this file so scenarios stay
// declarative and steps stay one-liners.
//
// The real app is pumped (KilometrikorvausApp) against the real on-device
// SQLite DB (wiped per scenario). Only external-world services
// (notifications/location/background/Sheets/OCR) are replaced with no-op
// Riverpod overrides, so no native dialogs or network are hit. In debug
// builds HomeScreen seeds two routes ("Töihin" Koti→Työ 54 km, "Kotiin"
// Työ→Koti 54 km), so every scenario starts from that deterministic state.

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:material_symbols_icons/material_symbols_icons.dart';

import 'package:kilometrikorvaus/main.dart';
import 'package:kilometrikorvaus/models/trip_leg.dart';
import 'package:kilometrikorvaus/models/update_info.dart';
import 'package:kilometrikorvaus/models/daily_allowance.dart';
import 'package:kilometrikorvaus/models/location_zone.dart';
import 'package:kilometrikorvaus/providers/position_provider.dart';
import 'package:kilometrikorvaus/providers/trip_provider.dart';
import 'package:kilometrikorvaus/providers/update_check_provider.dart';
import 'package:kilometrikorvaus/services/activity_recognition_service.dart';
import 'package:kilometrikorvaus/services/background_service.dart';
import 'package:kilometrikorvaus/services/bluetooth_trigger_service.dart';
import 'package:kilometrikorvaus/services/database_service.dart';
import 'package:kilometrikorvaus/services/file_opener_service.dart';
import 'package:kilometrikorvaus/services/location_service.dart';
import 'package:kilometrikorvaus/services/notification_service.dart';
import 'package:kilometrikorvaus/services/odometer_vision_service.dart';
import 'package:kilometrikorvaus/services/reminder_store.dart';
import 'package:kilometrikorvaus/services/sensor_registry.dart';
import 'package:kilometrikorvaus/services/sheets_service.dart';
import 'package:kilometrikorvaus/widgets/location_autocomplete.dart';
import 'package:kilometrikorvaus/services/update_service.dart';

// ─── Fakes ─────────────────────────────────────────────────────────────────

class _FakeNotificationService extends NotificationService {
  int arrivalReminderShownCount = 0;

  /// Makes the driving-notification cancel throw, standing in for a platform
  /// channel that fails mid-teardown. The step that sets it does not care
  /// which notification call it is — what matters is that it sits between
  /// the trip ending and the GPS being released.
  bool failCancelDrivingNotification = false;

  /// Notification ids cancelled through the BACKGROUND-isolate tap path
  /// ([handleStillDrivingBackgroundAction]) — the only path "Ajan yhä" is
  /// delivered to on Android. Recorded by the canceller seam the harness
  /// passes in [tapStillDrivingAction].
  final List<int> cancelledIds = [];

  @override
  Future<void> initialize() async {}
  @override
  Future<bool> requestPermission() async => true;
  @override
  Future<void> showDrivingNotification(TripLeg leg) async {}
  @override
  Future<void> showArrivalReminder(String destination) async {
    arrivalReminderShownCount++;
  }

  @override
  Future<void> scheduleTimeBasedReminder(String d, DateTime t) async {}
  @override
  Future<void> cancelDrivingNotification() async {
    if (failCancelDrivingNotification) {
      throw Exception('notification channel unavailable');
    }
  }

  @override
  Future<void> cancelReminders() async {}
  @override
  Future<void> cancelScheduledReminder() async {}

  @override
  Future<void> cancelCarStopPrompt() async {
    cancelledIds.add(NotificationService.carStopPromptId);
  }
}

class _FakeActivityRecognitionService extends ActivityRecognitionService {
  /// Latest activity that has been pushed into this fake. Cached so that a
  /// `Given activity recognition reports X` step placed BEFORE the
  /// `When I start the route` step still reaches BackgroundService: when
  /// BG subscribes, `onListen` replays this value into the controller.
  ///
  /// Without the replay, scenarios that push activity before the trip
  /// starts hit a dead window (no listener yet → broadcast `add` drops
  /// the event) and BG never learns the current activity; the reminder
  /// poll then fires with `_lastActivity = unknown` and the reminder is
  /// not suppressed.
  DrivingActivity _last = DrivingActivity.unknown;
  late final StreamController<DrivingActivity> _ctrl;

  _FakeActivityRecognitionService() {
    _ctrl = StreamController<DrivingActivity>.broadcast(
      onListen: () {
        if (_last != DrivingActivity.unknown && !_ctrl.isClosed) {
          _ctrl.add(_last);
        }
      },
    );
  }

  @override
  Stream<DrivingActivity> get activityStream => _ctrl.stream;
  @override
  Future<void> start() async {}
  @override
  Future<void> stop() async {}
  @override
  void dispose() {
    if (!_ctrl.isClosed) _ctrl.close();
  }

  void push(DrivingActivity a) {
    _last = a;
    if (!_ctrl.isClosed) _ctrl.add(a);
  }
}

/// Stands in for the platform channel behind the car-Bluetooth reminder.
/// There is no Bluetooth on the emulator, so a scenario says which devices
/// the phone is "paired" with and this answers accordingly.
class _FakeBluetoothTriggerService extends BluetoothTriggerService {
  final List<PairedDevice> paired = [];
  String? address;

  @override
  Future<bool> isSupported() async => true;

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<bool> requestPermission() async => true;

  @override
  Future<List<PairedDevice>> pairedDevices() async => List.of(paired);

  @override
  Future<String?> triggerAddress() async => address;

  @override
  Future<void> setTriggerAddress(String? value) async {
    address = value;
  }

  /// What the app last told the native receiver about an open trip. Null
  /// means it has never been told — which is also what a receiver reading a
  /// store the app has not written yet would see.
  bool? tripActive;

  @override
  Future<void> setTripActive(bool active) async {
    tripActive = active;
  }

  /// When the app last told the receiver the vehicle was at driving speed.
  /// Null is what a receiver reads when the app has nothing to offer, which
  /// the policy treats as "no evidence" and prompts on.
  DateTime? drivingEvidenceAt;

  @override
  Future<void> setDrivingEvidenceAt(DateTime? at) async {
    drivingEvidenceAt = at;
  }

  /// When the app last told the receiver the driver arrived home. Null is
  /// what a receiver reads when the app has never said, which the policy
  /// treats as "not home" and prompts on.
  DateTime? homeArrivalAt;

  @override
  Future<void> setHomeArrivalAt(DateTime? at) async {
    homeArrivalAt = at;
  }

  /// When the app last told the receiver the driver first set off today.
  /// Null means "not yet", which keeps the afternoon home check in play.
  DateTime? firstDepartureAt;

  @override
  Future<void> setFirstDepartureAt(DateTime? at) async {
    firstDepartureAt = at;
  }

  /// Where the app last told the receiver home is. Null means it does not
  /// know, so the receiver can never read the phone as being at home.
  ({double latitude, double longitude, double radiusMeters})? home;

  @override
  Future<void> setHomeZone(LocationZone? zone) async {
    home = zone == null
        ? null
        : (
            latitude: zone.latitude,
            longitude: zone.longitude,
            radiusMeters: zone.radiusMeters,
          );
  }

  /// A mileage button waiting to be collected, exactly as MainActivity holds
  /// one between the intent arriving and Dart asking for it.
  String? pendingAction;

  @override
  Future<String?> consumePendingAction() async {
    final action = pendingAction;
    pendingAction = null;
    return action;
  }
}

class _FakeUpdateService extends UpdateService {
  /// `null` → checkForUpdate returns null (i.e. "up to date").
  /// non-null → returned verbatim from checkForUpdate.
  UpdateInfo? mockUpdate;

  /// Set true when downloadAndInstall is called, so scenarios can
  /// assert the install path is reached without actually invoking the
  /// system package installer (which would fail in the test env).
  bool installCalled = false;

  /// When armed, `downloadAndInstall` reports some progress and then parks on
  /// this completer instead of returning — so a scenario can observe the
  /// in-flight "Ladataan…" UI before completing it. Released via
  /// [releaseHeldDownload].
  Completer<void>? downloadGate;

  @override
  Future<UpdateInfo?> checkForUpdate({
    required int currentBuildNumber,
    required bool useReleaseChannel,
  }) async {
    return mockUpdate;
  }

  @override
  Future<void> downloadAndInstall(
    UpdateInfo info, {
    void Function(int received, int? total)? onProgress,
  }) async {
    installCalled = true;
    // Report determinate mid-download progress so the UI shows a stable (non-
    // spinning) indicator the scenario can settle against.
    onProgress?.call(50, 100);
    final gate = downloadGate;
    if (gate != null) await gate.future;
  }
}

// Held outside the launchApp closure so step helpers
// (`pushActivity`, `expectArrivalReminderShownCount`, …) can reach them
// without going through the ProviderContainer.
_FakeNotificationService _fakeNotification = _FakeNotificationService();
_FakeActivityRecognitionService _fakeActivity =
    _FakeActivityRecognitionService();
_FakeUpdateService _fakeUpdate = _FakeUpdateService();
_FakeBluetoothTriggerService _fakeBluetooth = _FakeBluetoothTriggerService();

// Fake configuration a scenario sets BEFORE `the app is running`.
//
// launchApp builds fresh fakes so no scenario inherits another's state, which
// silently discards a Given that has to be in place *at startup* — the update
// mode the app's own check reads, or how long the first GPS fix takes. These
// hold that configuration across the rebuild; `a clean database` clears them
// at the top of each scenario.
String? _pendingUpdateMode;
Duration _pendingFixDelay = Duration.zero;

class _FakeLocationService extends LocationService {
  // Owns its own broadcast controller so scenarios can synthesise GPS
  // updates without touching real Geolocator. Used by the regression
  // scenario for the kilometer-tracking-predefined-routes bug to prove
  // that nothing in the app subscribes to live position updates anymore.
  final StreamController<Position> _fakeController =
      StreamController<Position>.broadcast();

  // Captured during `startMonitoringDestination`. Retained even after
  // `stopMonitoring` so scenarios can simulate the real-world race where
  // the proximity Timer in the live LocationService fires AFTER the trip
  // has ended (which is the bug behind the "notification keeps asking
  // me Olenko perillä" report). The arrival-reminder gate now lives in
  // BackgroundService and must short-circuit even when the proximity
  // callback fires late.
  Future<void> Function(String destination)? _onNearHome;
  String? _currentTarget;

  /// Where the running trip is heading, as the app told the location service.
  String? get currentTarget => _currentTarget;
  bool permissionGranted = false;

  // Whether the trip position stream is open. Unlike `_onNearHome` this IS
  // cleared by stopMonitoring, because the real stream stops delivering when
  // the trip ends — and the home screen's idle watch takes over.
  bool _tripStreamOpen = false;

  // Where the device "is". Read by the one-shot position calls and pushed
  // through the idle stream, so a scenario can move the driver around and
  // both the position chip and the nearby-route list follow.
  Position? currentPosition;

  /// The home screen's "where am I" stream (no trip running). Separate from
  /// [_fakeController] so a scenario can tell the two subscriptions apart.
  final StreamController<Position> _idleController =
      StreamController<Position>.broadcast();

  // ── Platform location requests ──────────────────────────────────────────
  //
  // On a real phone there is only ever ONE of these. `geolocator` caches a
  // single position stream per process: the second `getPositionStream` call
  // returns the first stream and silently discards the `LocationSettings`
  // handed to it, and the native request is torn down only when that
  // stream's LAST listener cancels. So a home-screen watch opened while a
  // trip is running is not a second, cheaper request — it is a second
  // listener on the trip's foreground-service, wake-locked, high-accuracy
  // one, and it keeps that alive after the trip ends (issue #91).
  //
  // The fake models the ownership, not the plumbing: two controllers so a
  // scenario can still tell the two subscriptions apart, plus the counters
  // below so it can assert what the phone would actually be paying for.
  int _idleWatchers = 0;

  /// Set the moment a home-screen watch is opened while the trip's stream is
  /// still up — the overlap that let the cheap watch inherit the expensive
  /// request.
  bool idleWatchOverlappedTrip = false;

  /// Whether the trip's (foreground-service) position stream is open.
  bool get tripTrackingOpen => _tripStreamOpen;

  /// Mirrors the real service: true for exactly as long as the trip owns the
  /// platform position stream. Callers gate on this to keep from opening a
  /// second one on top of it, so the fake has to answer it honestly.
  @override
  bool get isMonitoring => _tripStreamOpen;

  /// Whether the home screen's cheap watch is open.
  bool get idleWatchOpen => _idleWatchers > 0;

  /// Whether the app is holding any location request open at all.
  bool get locationRequestOpen => _tripStreamOpen || idleWatchOpen;

  @override
  Stream<Position> get positionStream => _fakeController.stream;

  @override
  Stream<Position> watchIdlePosition() {
    if (_tripStreamOpen) idleWatchOverlappedTrip = true;
    StreamSubscription<Position>? upstream;
    late final StreamController<Position> out;
    out = StreamController<Position>(
      onListen: () {
        _idleWatchers++;
        upstream = _idleController.stream.listen(out.add);
      },
      onCancel: () async {
        _idleWatchers--;
        await upstream?.cancel();
      },
    );
    return out.stream;
  }

  @override
  Future<bool> hasPermission() async => permissionGranted;
  @override
  Future<bool> hasPermissionGranted() async => permissionGranted;

  /// How long the next one-shot fix takes to come back. Real GPS can sit
  /// here for many seconds on a cold start, and the fake returning instantly
  /// is what hid a startup sequence that waited on it.
  Duration fixDelay = Duration.zero;

  @override
  Future<Position?> getCurrentPosition({
    Duration timeLimit = const Duration(seconds: 15),
    LocationAccuracy accuracy = LocationAccuracy.high,
  }) async {
    if (fixDelay > Duration.zero) await Future<void>.delayed(fixDelay);
    return permissionGranted ? currentPosition : null;
  }

  @override
  Future<Position?> getLastKnownPosition() async =>
      permissionGranted ? currentPosition : null;

  /// Move the device to [latitude],[longitude] and report it the way the
  /// platform would: through the idle stream while the home screen is
  /// watching, and through the trip stream while a trip is running.
  void moveTo(double latitude, double longitude) {
    final fix = makeFakePosition(latitude: latitude, longitude: longitude);
    currentPosition = fix;
    // The platform delivers nothing to an app without location permission,
    // so neither does the fake — that is what the "no permission" scenarios
    // are asserting about.
    if (!permissionGranted) return;
    if (!_idleController.isClosed) _idleController.add(fix);
    // The trip stream only exists while a trip is running; outside one, a
    // backgrounded app hears nothing until it resumes and asks again.
    if (_tripStreamOpen && !_fakeController.isClosed) {
      _fakeController.add(fix);
    }
  }

  @override
  Future<void> startMonitoringDestination(
    String destinationName,
    Future<void> Function(String destination) onArrived,
  ) async {
    _onNearHome = onArrived;
    _currentTarget = destinationName;
    // The real service gives up here when location is denied, leaving no
    // stream and no foreground service behind.
    _tripStreamOpen = permissionGranted;
    // The fake stands in for the platform, so it owes the registry the same
    // truth the real service reports — otherwise the Settings diagnostics
    // would have nothing to name.
    if (_tripStreamOpen) {
      SensorRegistry().acquired(
        SensorHold.tripLocation,
        detail: 'fake trip stream',
      );
    }
  }

  /// Makes the NEXT `stopMonitoring` throw with the stream still open — the
  /// one failure the teardown's own guards cannot recover from, since it is
  /// the teardown. Cleared as it fires, so the retry the watchdog makes
  /// succeeds and the scenario is really asking whether a retry happens.
  bool failNextStop = false;

  @override
  Future<void> stopMonitoring() async {
    // Deliberately do NOT clear `_onNearHome` / `_currentTarget` — see
    // the field comment above.
    if (failNextStop) {
      failNextStop = false;
      throw Exception('location channel unavailable');
    }
    _tripStreamOpen = false;
    SensorRegistry().released(SensorHold.tripLocation);
  }

  void pushFakePosition(Position p) {
    if (!_fakeController.isClosed) _fakeController.add(p);
  }

  Future<void> triggerNearHome() async {
    final cb = _onNearHome;
    final t = _currentTarget;
    if (cb != null && t != null) await cb(t);
  }

  // ── Continuous speed feed ───────────────────────────────────────────────
  //
  // A real position stream keeps producing fixes for as long as the vehicle
  // moves, and BackgroundService's movement signal is a *recency* check over
  // those fixes. A single pushed position would therefore go stale within one
  // poll and prove nothing, so scenarios drive a repeating feed instead —
  // which is also what lets `GPS reports driving speed` be stated BEFORE the
  // trip starts, since the broadcast controller has no replay and the
  // subscription is only opened by `onDrivingStarted`.
  Timer? _speedFeed;
  double _feedSpeedMps = 0.0;

  void startSpeedFeed(double mps) {
    _feedSpeedMps = mps;
    _speedFeed ??= Timer.periodic(
      const Duration(milliseconds: 100),
      (_) => pushFakePosition(makeFakePosition(speed: _feedSpeedMps)),
    );
  }

  void stopSpeedFeed() {
    _speedFeed?.cancel();
    _speedFeed = null;
  }
}

/// A synthetic GPS fix. Shared by the one-shot movement simulation and the
/// continuous speed feed so there is a single definition of "a position".
Position makeFakePosition({
  double latitude = 60.0,
  double longitude = 25.0,
  double speed = 0.0,
  DateTime? timestamp,
}) => Position(
  latitude: latitude,
  longitude: longitude,
  timestamp: timestamp ?? DateTime.now(),
  accuracy: 5.0,
  altitude: 0.0,
  altitudeAccuracy: 0.0,
  heading: 0.0,
  headingAccuracy: 0.0,
  speed: speed,
  speedAccuracy: 0.0,
);

// Single fake instance per launch so scenarios can reach it via
// `simulateGpsMovement` without going through the ProviderContainer.
_FakeLocationService _fakeLocation = _FakeLocationService();

/// Real [BackgroundService] driven by fake dependencies and a millisecond-
/// scale reminder duration, so scenarios can actually exercise the
/// "suppress reminder while in_vehicle / fire when not" logic without
/// waiting for the real 5-minute poll.
///
/// Wired with the same `_fakeNotification` / `_fakeLocation` /
/// `_fakeActivity` instances that the ProviderScope hands to the rest of
/// the app, so the scenario step `activity recognition reports X` can
/// push events to the very stream this service is subscribed to.
/// Steady-state poll (every reschedule AFTER the first tick of a trip).
/// 700ms — short, since the longer first-tick deferral below already covers
/// the `startTrip` settle window; reschedules only fire well into a
/// `waitForReminderBackstop` pump, so the listener still gets ample slack.
const Duration _testReminderDuration = Duration(milliseconds: 700);

/// First-tick deferral (the opening reminder of a trip). 1800ms — long enough
/// that `startTrip` (which does several pumpAndSettle rounds) finishes before
/// the timer fires, and strictly greater than [_testReminderDuration] so the
/// "first reminder is deferred" scenario can pump past the steady-state poll
/// without reaching this first tick. The production default is 30 minutes
/// (see [BackgroundService.defaultFirstReminderDuration]).
const Duration _testFirstReminderDuration = Duration(milliseconds: 1800);

/// In-vehicle recency window for tests. Shorter than one steady-state poll
/// (700ms) so scenarios that push `in_vehicle` and then a stop still see the
/// prompt on the NEXT tick; the traffic-light scenario stretches it via
/// [setLongInVehicleRecencyWindow]. Production default is 10 minutes
/// ([BackgroundService.defaultInVehicleRecencyWindow]).
const Duration _testInVehicleRecencyWindow = Duration(milliseconds: 300);

/// Sensor stand-down delay for tests: far beyond any pump a scenario
/// performs, so a trip never stands down by accident while the harness is
/// settling the UI. The scenarios that want a stand-down shorten it at the
/// moment they want it (see [waitForSensorStandDown]). Production default is
/// 15 minutes ([BackgroundService.defaultSensorStandDownDelay]).

/// GPS movement recency window for tests. Same reasoning as the in-vehicle
/// window above: shorter than one steady-state poll, so a scenario that stops
/// the vehicle sees the prompt on the next tick rather than having to pump out
/// a production-length window. Production default is 5 minutes
/// ([BackgroundService.defaultMovementRecencyWindow]).
const Duration _testMovementRecencyWindow = Duration(milliseconds: 300);

/// Live reference to the real [BackgroundService] handed to the
/// ProviderScope this scenario is running against. Held so step helpers
/// (`tapArrivalAction`, `setLongInVehicleRecencyWindow`) can invoke methods
/// on it directly.
BackgroundService? _testBackgroundService;

/// The real, on-device [ReminderStore] shared by the test BackgroundService
/// and the background-isolate tap path in [tapStillDrivingAction] — the
/// same SharedPreferences-backed channel production uses to carry the
/// "Ajan yhä" snooze across isolates. Cleared per scenario in [launchApp].
final ReminderStore _testReminderStore = ReminderStore();

BackgroundService _buildTestBackgroundService() {
  final bg = BackgroundService(
    notificationService: _fakeNotification,
    locationService: _fakeLocation,
    activityService: _fakeActivity,
    carReminder: _fakeBluetooth,
    reminderStore: _testReminderStore,
    reminderDuration: _testReminderDuration,
    firstReminderDuration: _testFirstReminderDuration,
    inVehicleRecencyWindow: _testInVehicleRecencyWindow,
    movementRecencyWindow: _testMovementRecencyWindow,
    sensorStandDownDelay: const Duration(seconds: 60),
    // Same reasoning as the stand-down delay above: far beyond any pump, so
    // no scenario trips the watchdog by accident. The scenarios that want it
    // shorten it at the moment they want it (see [waitForSensorWatchdog]).
    sensorWatchdogInterval: const Duration(seconds: 60),
  );
  _testBackgroundService = bg;
  return bg;
}

/// Stands in for the Google round-trip. Unlike the pure stub it replaces, it
/// actually calls `onSynced`, so the `synced` flag and the
/// "n synkronoimatta" chip behave the way they do in production.
class _FakeSheetsService extends SheetsService {
  /// Flipped by the `I am signed in to Google` step.
  bool signedIn = false;

  /// Flipped by `the configured spreadsheet is no longer accessible` —
  /// the post-migration state where the stored id points at a file the
  /// `drive.file` scope does not cover. The next resolve creates a
  /// replacement and the app must re-sync everything into it.
  bool accessDenied = false;

  @override
  Future<bool> get isSignedIn async => signedIn;
  @override
  Future<void> signIn() async => signedIn = true;
  @override
  Future<void> signOut() async => signedIn = false;

  SheetsTarget _target(String id, {required bool created}) => SheetsTarget(
    id: id,
    url: SheetsService.urlFor(id),
    title: SheetsService.defaultSpreadsheetTitle,
    created: created,
  );

  @override
  Future<SheetsTarget> createSpreadsheet({
    String title = SheetsService.defaultSpreadsheetTitle,
    required String tabName,
  }) async => _target('test-sheet-id', created: true);

  @override
  Future<SheetsTarget> ensureSpreadsheet({
    required String? sheetId,
    required String tabName,
  }) async {
    if (accessDenied) {
      accessDenied = false; // the replacement IS accessible
      return _target('test-sheet-id-2', created: true);
    }
    if (sheetId == null || sheetId.isEmpty) {
      return _target('test-sheet-id', created: true);
    }
    return _target(sheetId, created: false);
  }

  /// Travel days written as their own rows in the last sync, so a scenario
  /// can assert that a day with no driving still reaches the spreadsheet.
  final List<DailyAllowance> allowanceDaysSent = [];

  @override
  Future<int> appendLegs(
    List<TripLeg> legs, {
    required String sheetId,
    required String sheetTab,
    List<int>? deletedLegIds,
    List<DailyAllowance> allowanceDays = const [],
    Future<void> Function(int legId)? onSynced,
  }) async {
    for (final leg in legs) {
      if (leg.id != null) await onSynced?.call(leg.id!);
    }
    allowanceDaysSent
      ..clear()
      ..addAll(allowanceDays);
    return legs.length + allowanceDays.length;
  }
}

// Single fake instance per launch, so the sign-in / access steps can reach
// the very service the ProviderScope handed to the app.
_FakeSheetsService _fakeSheets = _FakeSheetsService();

class _FakeOdometerVisionService extends OdometerVisionService {
  @override
  Future<OdometerVisionResult?> extractOdometer(
    String imagePath, {
    int? expectedHint,
  }) async => null;
}

/// Records the "open in external app" call instead of firing a native
/// ACTION_VIEW intent (which would leave the test on an app chooser).
class _FakeFileOpenerService extends FileOpenerService {
  String? openedPath;
  @override
  Future<String?> open(String path) async {
    openedPath = path;
    return null;
  }
}

final _fakeFileOpener = _FakeFileOpenerService();

// ─── Low-level helpers ─────────────────────────────────────────────────────

Future<void> resetDatabase() async {
  final db = await DatabaseService.database;
  await db.delete('expenses');
  await db.delete('trip_legs');
  await db.delete('routes');
  await db.delete('settings');
  await db.delete('deleted_leg_ids');
  // Zones are learned automatically now (LocationService.rememberPlace), so
  // one scenario's trip would otherwise decide what the next one considers
  // "nearby".
  await db.delete('location_zones');
  // Päivärahat outlive their legs by design (a travel day can have none), so
  // they need clearing explicitly or one scenario's trip pays the next one.
  await db.delete('daily_allowances');
  // Pre-launch fake configuration belongs to one scenario only.
  _pendingUpdateMode = null;
  _pendingFixDelay = Duration.zero;
}

/// Fixed pumps without settling — for transient UI (SnackBars) that
/// pumpAndSettle would otherwise wait out and dismiss.
Future<void> pumpFor(WidgetTester tester, [int ms = 800]) async {
  final steps = (ms / 100).ceil();
  for (var i = 0; i < steps; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// pumpAndSettle that won't hang forever on a transient progress spinner.
Future<void> settle(WidgetTester tester, [int timeoutMs = 6000]) async {
  try {
    await tester.pumpAndSettle(
      const Duration(milliseconds: 50),
      EnginePhase.sendSemanticsUpdate,
      Duration(milliseconds: timeoutMs),
    );
  } catch (_) {
    for (var i = 0; i < 25; i++) {
      await tester.pump(const Duration(milliseconds: 120));
    }
  }
}

/// Pump until [f] matches at least one widget (or [timeoutMs] elapses).
Future<void> waitFor(
  WidgetTester tester,
  Finder f, {
  int timeoutMs = 10000,
}) async {
  final deadline = DateTime.now().add(Duration(milliseconds: timeoutMs));
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 100));
    if (f.evaluate().isNotEmpty) return;
  }
}

/// Scroll [f] into view inside the first Scrollable (lazy lists don't build
/// off-screen widgets). Swallows not-found so the caller's expect reports it.
///
/// Being in the tree is not the same as being tappable: a ListView builds a
/// cache extent beyond the viewport, so a widget can be found and still sit
/// below the bottom edge — which matters on the 800×600 host surface, where
/// the tail of the Settings form does exactly that. Pass [force] to scroll
/// anyway; the callers that only need presence keep the cheap early-out.
Future<void> scrollIntoView(
  WidgetTester tester,
  Finder f, {
  bool force = false,
}) async {
  if (!force && f.evaluate().isNotEmpty) return; // present, don't scroll
  final sc = find.byType(Scrollable);
  final count = sc.evaluate().length;
  if (count == 0) return;
  // Neither `.first` nor `.last` is reliable: the tree holds many
  // Scrollables that are not the one we want — every EditableText wraps
  // one (single-line, often horizontal / maxScrollExtent == 0), and a
  // pushed route leaves the previous screen's scrollables (e.g. the
  // horizontal RouteChipRow, or Home's lists behind a dialog/route) in
  // the tree. Probe each vertical, scrollable candidate, but RESTORE its
  // offset if it didn't reveal the target — otherwise an over-eager probe
  // leaves unrelated lists (e.g. the Settings ListView) scrolled away and
  // breaks later steps in the same scenario.
  for (var i = 0; i < count; i++) {
    final candidate = sc.at(i);
    ScrollPosition pos;
    try {
      pos = tester.state<ScrollableState>(candidate).position;
    } catch (_) {
      continue;
    }
    if (pos.axis != Axis.vertical) continue;
    if (pos.maxScrollExtent <= 0.0) continue;
    final original = pos.pixels;
    try {
      await tester.scrollUntilVisible(
        f,
        300,
        scrollable: candidate,
        maxScrolls: 15,
      );
    } catch (_) {}
    if (f.evaluate().isNotEmpty && (!force || _isOnScreen(tester, f))) return;
    // Wrong scrollable — undo the probe so we don't displace it for
    // subsequent finders.
    try {
      tester.state<ScrollableState>(candidate).position.jumpTo(original);
      await tester.pump();
    } catch (_) {}
  }
}

/// Whether [f]'s first match is inside the test surface, i.e. a tap on its
/// centre would actually hit it.
bool _isOnScreen(WidgetTester tester, Finder f) {
  if (f.evaluate().isEmpty) return false;
  try {
    final centre = tester.getCenter(f.first);
    final surface =
        Offset.zero & (tester.view.physicalSize / tester.view.devicePixelRatio);
    return surface.contains(centre);
  } catch (_) {
    return false;
  }
}

Finder get _odometerField => find.ancestor(
  of: find.text('Matkamittari (km)'),
  matching: find.byType(TextField),
);

Finder get _arrivalOdoField => find.ancestor(
  of: find.text('Matkamittari perillä (km)'),
  matching: find.byType(TextField),
);

Finder _formField(String label) =>
    find.ancestor(of: find.text(label), matching: find.byType(TextFormField));

Finder _dialogField(String label) =>
    find.ancestor(of: find.text(label), matching: find.byType(TextField));

// ─── Step-level actions (called from step definitions) ─────────────────────

Future<void> launchApp(WidgetTester tester) async {
  _fakeFileOpener.openedPath = null;
  // Dispose the previous scenario's BackgroundService so its in-process
  // Timer (which, after the "still driving" test, can keep rescheduling
  // itself while it observes in_vehicle) doesn't leak into this run.
  _testBackgroundService?.dispose();
  _testBackgroundService = null;
  // SharedPreferences persists across scenarios on the device — wipe the
  // reminder state so a snooze written by one scenario can't silence the
  // reminders of the next.
  await _testReminderStore.clear();
  // Stop the previous scenario's GPS feed before dropping the fake, so its
  // periodic Timer doesn't outlive the test that started it.
  _fakeLocation.stopSpeedFeed();
  // A scenario must not inherit the previous one's sensor holds — the
  // registry is process-wide by design, so the harness owns clearing it.
  SensorRegistry().resetForTesting();
  _fakeLocation = _FakeLocationService();
  _fakeNotification = _FakeNotificationService();
  _fakeActivity = _FakeActivityRecognitionService();
  _fakeUpdate = _FakeUpdateService();
  _fakeBluetooth = _FakeBluetoothTriggerService();
  _fakeSheets = _FakeSheetsService();
  // Carry over anything a Given set before the app was launched.
  if (_pendingUpdateMode != null) _applyUpdateServiceMode(_pendingUpdateMode!);
  _fakeLocation.fixDelay = _pendingFixDelay;
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        notificationServiceProvider.overrideWithValue(_fakeNotification),
        locationServiceProvider.overrideWithValue(_fakeLocation),
        activityRecognitionServiceProvider.overrideWithValue(_fakeActivity),
        backgroundServiceProvider.overrideWithValue(
          _buildTestBackgroundService(),
        ),
        sheetsServiceProvider.overrideWithValue(_fakeSheets),
        odometerVisionServiceProvider.overrideWithValue(
          _FakeOdometerVisionService(),
        ),
        fileOpenerServiceProvider.overrideWithValue(_fakeFileOpener),
        updateServiceProvider.overrideWithValue(_fakeUpdate),
        bluetoothTriggerServiceProvider.overrideWithValue(_fakeBluetooth),
      ],
      child: const KilometrikorvausApp(),
    ),
  );
  await settle(tester);
  // Wait for the 2nd seeded route so post-frame seeding finishes before the
  // scenario proceeds (and before teardown — else RouteNotifier-after-dispose).
  await waitFor(tester, find.text('Kotiin'));
  await settle(tester);
}

// The MainBottomNav now renders on every primary destination, so when a
// sub-screen is pushed both Home's NavigationBar (offstage under the
// pushed route) and the sub-screen's own NavigationBar are in the tree,
// and a bare `find.byIcon(...)` matches twice. We always tap `.first`
// (Home's icon in tree order): tapping it triggers Home's MainBottomNav
// which popUntil(isFirst) + push, so a "re-open" from a sub-screen
// yields a fresh target screen — exactly what scenarios like "Km rate
// persists across reopen" depend on.

Future<void> openSettings(WidgetTester tester) async {
  await waitFor(tester, find.byIcon(Symbols.settings));
  await tester.tap(find.byIcon(Symbols.settings).first);
  await settle(tester);
}

Future<void> openRoutes(WidgetTester tester) async {
  // Doesn't depend on any routes being seeded, so empty-state scenarios
  // can still open the screen.
  await waitFor(tester, find.byIcon(Symbols.alt_route));
  await tester.tap(find.byIcon(Symbols.alt_route).first);
  await settle(tester);
}

Future<void> openHistory(WidgetTester tester) async {
  // Historia uses Icons.history (not Symbols.history) — the Material
  // Symbols variable-font axis was not rendering the 0xe8b3 glyph
  // reliably.
  await tester.tap(find.byIcon(Icons.history).first);
  await settle(tester);
}

Future<void> goBack(WidgetTester tester) async {
  await tester.tap(find.byType(BackButton));
  await settle(tester);
}

Future<void> expectVisible(WidgetTester tester, String text) async {
  final f = find.text(text);
  // Poll first (no scroll) so a transient/animating frame doesn't trigger
  // a destructive scroll away from an already-present (e.g. top) widget.
  await waitFor(tester, f, timeoutMs: 6000);
  if (f.evaluate().isEmpty) await scrollIntoView(tester, f);
  expect(f, findsWidgets);
}

Future<void> expectAbsent(WidgetTester tester, String text) async {
  expect(find.text(text), findsNothing);
}

/// Assert a persisted settings value in the on-device SQLite DB. More
/// reliable than re-reading a rebuilt, lazily-laid-out Settings screen.
Future<void> expectSetting(
  WidgetTester tester,
  String key,
  String value,
) async {
  String? actual;
  final deadline = DateTime.now().add(const Duration(seconds: 4));
  while (DateTime.now().isBefore(deadline)) {
    actual = await DatabaseService.getSetting(key);
    if (actual == value) return;
    await tester.pump(const Duration(milliseconds: 200));
  }
  expect(actual, value);
}

Future<void> expectContains(WidgetTester tester, String text) async {
  final f = find.textContaining(text);
  await waitFor(tester, f, timeoutMs: 6000);
  if (f.evaluate().isEmpty) await scrollIntoView(tester, f);
  expect(f, findsWidgets);
}

/// The substring twin of [expectAbsent]. Scrolls first, because "not on the
/// screen right now" and "not in the page at all" are different claims and
/// only the second one is worth asserting.
Future<void> expectNotContains(WidgetTester tester, String text) async {
  final f = find.textContaining(text);
  if (f.evaluate().isNotEmpty) await scrollIntoView(tester, f);
  expect(f, findsNothing);
}

Future<void> tapText(WidgetTester tester, String text) async {
  final f = find.text(text);
  if (f.evaluate().isEmpty) await scrollIntoView(tester, f);
  // When the same label appears in both an interactive widget (chip,
  // button) and a non-interactive one (heading, preview card), `f.first`
  // is whichever comes earlier in tree order — that's not necessarily
  // the tappable one. Prefer a Text descendant of an InkWell so the tap
  // hits the chip/button rather than a label that just happens to
  // display the same string.
  final tappable = find.descendant(
    of: find.byType(InkWell),
    matching: find.text(text),
  );
  final target = tappable.evaluate().isNotEmpty ? tappable.first : f.first;
  // Built but below the fold: tapping would derive an offset outside the
  // surface and silently miss. Scroll it up first.
  if (!_isOnScreen(tester, target)) {
    await scrollIntoView(tester, target, force: true);
  }
  // A scroll still in flight leaves the finder's rect stale, and the tap then
  // lands on whatever has since moved into that spot — which is how adding
  // one row to Settings made three unrelated update-check scenarios tap a
  // text field instead of "Tarkista päivitykset". Finish the scroll, then let
  // it stop moving, before deriving the tap point.
  try {
    await tester.ensureVisible(target);
  } catch (_) {
    // Not inside a viewport (a dialog, a fixed header): nothing to scroll.
  }
  await settle(tester);
  await tester.tap(target);
  await settle(tester);
}

Future<void> enterSettingsField(
  WidgetTester tester,
  String value,
  String label,
) async {
  final f = _formField(label);
  if (f.evaluate().isEmpty) await scrollIntoView(tester, f);
  await tester.ensureVisible(f.first);
  await tester.pump(const Duration(milliseconds: 100));
  await tester.tap(f.first);
  await tester.pump(const Duration(milliseconds: 200));

  // Write directly to the TextFormField's controller rather than going
  // through `tester.enterText`. The latter routes through the single test
  // TextInput connection, which races with whatever EditableText was
  // focused first (in Settings, the topmost TextFormField wins the
  // connection on screen open). For deep fields (e.g. Sheet tab, the last
  // TextFormField in the form) the typed value silently lands on the
  // wrong field and the test then sees the default value in the DB.
  // Direct controller writes always reach the intended field; the on-
  // change listeners that matter for our forms (FormField validators,
  // save-button-state listeners) all fire from the controller, so this
  // is observationally equivalent to a real keystroke.
  //
  // We retry the write up to 5 times because Settings has several
  // async-rebuild sources (ref.watch(settingsProvider).debugLogging,
  // ref.watch(updateCheckProvider) inside the version card, FormField
  // validators) that can fire a rebuild right after the controller
  // write — and in some races the rebuild lands a stale value on
  // `tfWidget.controller`. Re-reading the controller each iteration
  // also protects against the TextFormField rebuilding with a fresh
  // widget reference.
  String observed = '';
  for (var attempt = 0; attempt < 5; attempt++) {
    final tfWidget = tester.widget<TextFormField>(f.first);
    final ctrl = tfWidget.controller;
    if (ctrl == null) {
      // No controller — fall back to enterText so we still type
      // *something* and the failure shows up at the assertion.
      await tester.enterText(f, value);
      await tester.pump(const Duration(milliseconds: 200));
      observed = value;
      break;
    }
    ctrl.text = value;
    ctrl.selection = TextSelection.collapsed(offset: value.length);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    observed = ctrl.text;
    if (observed == value) break;
  }
  expect(
    observed,
    value,
    reason:
        "enterSettingsField('$value', '$label'): the controller still "
        "reads '$observed' after 5 write retries — Settings form has a "
        'rebuild source that reverts the write.',
  );
}

Future<void> enterDialogField(
  WidgetTester tester,
  String value,
  String label,
) async {
  await tester.enterText(_dialogField(label), value);
}

Future<void> saveSettings(WidgetTester tester) async {
  // Close the soft keyboard (it shrinks the list and fights scrolling).
  // The deepest field (Sheet tab, in the Google Sheets card) sits behind
  // several other cards, so reflow after the keyboard closes can move the
  // Tallenna button further than a single pump captures — let things
  // settle before we start hunting for it.
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pump(const Duration(milliseconds: 300));
  await settle(tester);

  // Scope the scroll target to the Settings Form's ListView. After the
  // home NavigationBar landed, Home's body lost ~80px and its top-zone
  // SingleChildScrollView now has non-zero maxScrollExtent. Home stays
  // in the tree under the pushed Settings route, so a generic "first
  // vertical scrollable" probe lands on Home's top zone instead of
  // Settings and the Tallenna button never builds. Form is used only by
  // Settings (lib/screens/settings_screen.dart), so scoping by Form
  // pins the scroll to the right list.
  final settingsScrollable = find.descendant(
    of: find.byType(Form),
    matching: find.byType(Scrollable),
  );

  // The Save button is the last child of a lazy ListView, so its
  // maxScrollExtent grows as more rows build. A single jumpTo can land
  // short and never build the button — re-jump to the (growing) bottom
  // until the button is actually in the tree.
  final btn = find.widgetWithText(FilledButton, 'Tallenna');
  for (var i = 0; i < 12 && btn.evaluate().isEmpty; i++) {
    if (settingsScrollable.evaluate().isNotEmpty) {
      try {
        final pos = tester
            .state<ScrollableState>(settingsScrollable.first)
            .position;
        if (pos.axis == Axis.vertical && pos.maxScrollExtent > 0.0) {
          pos.jumpTo(pos.maxScrollExtent);
        }
      } catch (_) {}
    }
    await tester.pump(const Duration(milliseconds: 200));
  }
  await settle(tester);
  if (btn.evaluate().isEmpty) {
    // The Tallenna button never materialised in the tree. Don't silently
    // return — that defers the failure to a downstream `expectSetting`
    // assertion seconds later and hides the real cause. Fail here so the
    // test report points at the actual problem.
    fail(
      'saveSettings: "Tallenna" FilledButton never appeared after 12 '
      'jumpTo(maxScrollExtent) attempts on the Settings Form scrollable. '
      'The Settings ListView did not build down to its last child — '
      'either the list is too long for the scroll budget, or the button '
      'moved.',
    );
  }
  await tester.ensureVisible(btn.first);
  await settle(tester);
  await tester.tap(btn.first, warnIfMissed: false);
  await pumpFor(tester, 1000); // keep the transient SnackBar visible
}

Future<void> startTrip(WidgetTester tester, String route, int odometer) async {
  // Tap the route chip on the home screen to select it as a shortcut.
  // The chip is inside a RouteChip widget in the RouteChipRow.
  await waitFor(tester, find.text(route));
  await tester.tap(find.text(route).first);
  await settle(tester);
  // The StartCard now shows "Reitti: $route" — verify it took effect.
  await waitFor(tester, find.textContaining('Reitti:'));

  // Enter odometer in the StartCard field (on home, not in a dialog).
  await tester.enterText(_odometerField, '$odometer');

  // Tap "Aloita ajo" on the StartCard (bottom of home screen).
  final startBtn = find.widgetWithText(FilledButton, 'Aloita ajo');
  await scrollIntoView(tester, startBtn);
  await tester.tap(startBtn.first);
  await settle(tester);
  await waitFor(tester, find.widgetWithText(FilledButton, 'Olen perillä'));
}

Future<void> startAdHoc(WidgetTester tester, String from, int odometer) async {
  // The LocationChip auto-resolves GPS; in the test suite the fake
  // LocationService returns no permission, so the chip shows a fallback.
  // Tap the chip to open the override dialog and set the start location.
  //
  // This step MUST set the location: if it silently no-ops, the trip
  // starts from AppSettings.homeLocation ('Koti') and the saved ad-hoc
  // route becomes 'Koti -> ...' instead of '<from> -> ...', which only
  // surfaces much later as a confusing "0 widgets" on the routes page.
  // So every stage asserts, failing loudly at the real point of breakage.
  final chip = find.byType(InputChip);
  await scrollIntoView(tester, chip);
  await waitFor(tester, chip);
  await tester.ensureVisible(chip.first);
  await tester.tap(chip.first);
  await settle(tester);

  // Confirm the override dialog actually opened.
  await waitFor(tester, find.text('Muuta sijainti'));
  expect(
    find.text('Muuta sijainti'),
    findsOneWidget,
    reason:
        'LocationChip override dialog did not open after tapping the '
        'chip; the ad-hoc start location would silently fall back to '
        "AppSettings.homeLocation ('Koti').",
  );

  // Target the dialog's autocomplete field directly: there is exactly one
  // TextField inside the 'Muuta sijainti' AlertDialog. Going via the
  // 'Sijainti' label finder is fragile — InputDecorator renders the label
  // as multiple Text widgets during the floating-label animation, and the
  // StartCard's odometer field is also in the tree behind the modal.
  final locField = find.descendant(
    of: find.byType(AlertDialog),
    matching: find.byType(TextField),
  );
  // Tap first to force focus onto the dialog field — without it, focus
  // can stay on the StartCard's auto-focused odometer field and enterText
  // routes through the wrong EditableText connection.
  //
  // We avoid `tester.enterText` here for one specific reason: it routes
  // through the single test TextInput connection, and on a cold dialog
  // the StartCard's auto-focused odometer field is still the "current"
  // connection while RawAutocomplete is wiring up. Even with tap +
  // pump + retry the typed value occasionally lands on the odometer
  // field instead of ours. Writing directly to the TextEditingController
  // on the TextField widget bypasses that race — RawAutocomplete still
  // sees the change (its optionsBuilder listens to the controller), and
  // the "Käytä" button still reads ctrl.text on press, so the rest of
  // the flow is identical to a real keystroke.
  await tester.tap(locField.first);
  // pumpAndSettle (via settle) instead of a fixed 200ms pump: wait until
  // the dialog stops rebuilding before we read the controller. On the
  // 3rd ad-hoc scenario in a run, the fixed pump occasionally landed
  // mid-rebuild and a subsequent write was reverted to the dialog's
  // initial value ('Koti' from AppSettings.homeLocation).
  await settle(tester);
  // Retry the controller write a few times. The first write can still
  // race with RawAutocomplete's listener wiring on the first focus —
  // the controller write itself succeeds, but a follow-up frame can
  // revert ctrl.text back to its initial value as the options overlay
  // settles. Re-reading the controller each iteration also protects
  // against the TextField rebuilding with a fresh controller reference.
  // The Käytä button reads ctrl.text.trim() on press, so the controller
  // is the source of truth that matters for propagation downstream.
  String observed = '';
  for (var attempt = 0; attempt < 5; attempt++) {
    final tfWidget = tester.widget<TextField>(locField.first);
    final ctrl = tfWidget.controller;
    expect(
      ctrl,
      isNotNull,
      reason:
          "Muuta sijainti dialog's TextField has no controller — the "
          'LocationAutocomplete API changed and the harness needs updating.',
    );
    ctrl!.text = from;
    ctrl.selection = TextSelection.collapsed(offset: from.length);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    observed = ctrl.text;
    if (observed == from) break;
  }
  expect(
    observed,
    from,
    reason:
        "Direct controller write to 'Muuta sijainti' dialog field did "
        "not stick after 5 retries: expected '$from' but controller "
        "has '$observed'. The TextField finder may be matching a stale "
        'or different field.',
  );

  final useBtn = find.widgetWithText(FilledButton, 'Käytä');
  await tester.tap(useBtn.first);
  await settle(tester);

  // The chip now renders the chosen label; if it doesn't, the location
  // never propagated and the rest of the scenario would silently run
  // from 'Koti'. Fail here instead.
  await waitFor(tester, find.text(from));
  expect(
    find.text(from),
    findsWidgets,
    reason:
        "Start location '$from' was not applied to the LocationChip; "
        "the ad-hoc trip would start from 'Koti' and the saved route "
        "would be 'Koti -> ...' instead of '$from -> ...'.",
  );

  await tester.enterText(_odometerField, '$odometer');
  final startBtn = find.widgetWithText(FilledButton, 'Aloita ajo');
  await scrollIntoView(tester, startBtn);
  await tester.tap(startBtn.first);
  await settle(tester);
  await waitFor(tester, find.widgetWithText(FilledButton, 'Olen perillä'));
}

Future<void> arriveAdHoc(WidgetTester tester, String to, int odometer) async {
  await settle(tester);
  await waitFor(tester, find.widgetWithText(FilledButton, 'Olen perillä'));
  // The first "Olen perillä" is the in-card CTA (which opens the arrival
  // dialog); the bottom-anchored duplicate is last in tree order.
  await tester.tap(find.widgetWithText(FilledButton, 'Olen perillä').first);
  await settle(tester);
  await waitFor(tester, _dialogField('Määränpää'));
  await tester.enterText(_dialogField('Määränpää'), to);
  await tester.enterText(_arrivalOdoField, '$odometer');
  await waitFor(tester, find.widgetWithText(FilledButton, 'Lopeta ajo'));
  await tester.tap(find.widgetWithText(FilledButton, 'Lopeta ajo').first);
  await settle(tester);
}

/// Start a trip without touching the location chip: odometer, "Aloita ajo",
/// nothing else. This is the path where the chip's label is the app's own
/// guess (the configured home location behind "(edellinen)"), so it is what
/// proves a guess is never recorded as a place.
Future<void> startFreeTrip(WidgetTester tester, int odometer) async {
  await tester.enterText(_odometerField, '$odometer');
  final startBtn = find.widgetWithText(FilledButton, 'Aloita ajo');
  await scrollIntoView(tester, startBtn);
  await tester.tap(startBtn.first);
  await settle(tester);
  await waitFor(tester, find.widgetWithText(FilledButton, 'Olen perillä'));
}

/// Assert the app has learned [name] as a place, reading the zone table
/// directly. Deliberately not a screen assertion: learning is invisible by
/// design, so the database is the only honest witness.
Future<void> expectPlaceRemembered(WidgetTester tester, String name) async {
  final zones = await _pollForPlace(tester, name, expected: true);
  expect(
    zones.where((z) => z.name.trim().toLowerCase() == name.toLowerCase()),
    isNotEmpty,
    reason:
        "the app did not remember '\$name' — the driver would have to teach "
        'it that place by hand, which is exactly what must never happen',
  );
}

/// Assert the app has NOT learned [name]. Guards the rule that a location the
/// app merely guessed (or a route's assumption about where its start is) is
/// never pinned to coordinates — once written, a wrong place would stick.
Future<void> expectPlaceNotRemembered(WidgetTester tester, String name) async {
  final zones = await _pollForPlace(tester, name, expected: false);
  expect(
    zones.where((z) => z.name.trim().toLowerCase() == name.toLowerCase()),
    isEmpty,
    reason:
        "the app recorded '\$name' from a location it was only guessing at; "
        'that guess would name the wrong spot for as long as it exists',
  );
}

/// Learning is fire-and-forget (it never blocks a trip) and may take a fresh
/// fix first, so both assertions have to give it a moment. Pumping — rather
/// than sleeping — keeps the app's own futures running.
Future<List<LocationZone>> _pollForPlace(
  WidgetTester tester,
  String name, {
  required bool expected,
}) async {
  final wanted = name.trim().toLowerCase();
  var zones = await DatabaseService.getAllLocationZones();
  for (var i = 0; i < 20; i++) {
    final found = zones.any((z) => z.name.trim().toLowerCase() == wanted);
    if (found == expected) return zones;
    await tester.pump(const Duration(milliseconds: 100));
    zones = await DatabaseService.getAllLocationZones();
  }
  return zones;
}

/// Save a known location (a [LocationZone]) the way Settings → Sijaintialueet
/// would, so scenarios can place the driver at a named spot.
Future<void> addKnownLocation(
  String name,
  double latitude,
  double longitude,
) async {
  await DatabaseService.insertLocationZone(
    LocationZone(
      name: name,
      latitude: latitude,
      longitude: longitude,
      createdAt: DateTime.now().toIso8601String(),
    ),
  );
}

/// Move the device and let the app react: the home screen's position chip
/// and its nearby-route row both hang off the resulting fix.
Future<void> reportGpsPosition(
  WidgetTester tester,
  double latitude,
  double longitude,
) async {
  _fakeLocation.moveTo(latitude, longitude);
  await settle(tester);
}

/// Push two synthetic GPS fixes ~[km] kilometres apart through the fake
/// LocationService's broadcast stream. Used to prove that the active-trip
/// distance is not inflated by GPS deltas (the kilometer-tracking-
/// predefined-routes regression). One degree of latitude is ~111.32 km, so
/// shifting the second fix by `km / 111.32` degrees gives the expected
/// haversine delta.
Future<void> simulateGpsMovement(WidgetTester tester, double km) async {
  final now = DateTime.now();
  Position make(double lat, double lon) =>
      makeFakePosition(latitude: lat, longitude: lon, timestamp: now);

  _fakeLocation.pushFakePosition(make(60.0, 25.0));
  await tester.pump(const Duration(milliseconds: 50));
  _fakeLocation.pushFakePosition(make(60.0 + km / 111.32, 25.0));
  await tester.pump(const Duration(milliseconds: 50));
}

/// Start a continuous feed of fixes at motorway speed (25 m/s ≈ 90 km/h),
/// well above [MovementSignal.defaultHighSpeedMps].
void setGpsDrivingSpeed() {
  _fakeLocation.startSpeedFeed(25.0);
}

/// Keep the feed running but drop to a standstill, so the movement signal
/// goes stale and the arrival prompt becomes reachable again.
void setGpsStopped() {
  _fakeLocation.startSpeedFeed(0.0);
}

Future<void> arrive(WidgetTester tester, int odometer) async {
  // Let the route-screen pop finish so only Home's active card remains
  // (both screens show an "Olen perillä" button mid-transition).
  await settle(tester);
  await waitFor(tester, find.widgetWithText(FilledButton, 'Olen perillä'));
  // Tap the in-card CTA (first in tree) which opens the arrival dialog.
  await tester.tap(find.widgetWithText(FilledButton, 'Olen perillä').first);
  await settle(tester);
  await fillArrivalDialog(tester, odometer);
}

/// Fills the already-open arrival dialog's odometer field and taps
/// "Lopeta ajo". The dialog can be opened by the in-card CTA, the bottom
/// CTA, or the notification "Olen perillä" action — they all share it.
Future<void> fillArrivalDialog(WidgetTester tester, int odometer) async {
  await waitFor(tester, _arrivalOdoField);
  await tester.enterText(_arrivalOdoField, '$odometer');
  await waitFor(tester, find.widgetWithText(FilledButton, 'Lopeta ajo'));
  await tester.tap(find.widgetWithText(FilledButton, 'Lopeta ajo').first);
  await settle(tester);
}

Future<void> addRoute(
  WidgetTester tester,
  String name,
  String from,
  String to,
  int km,
) async {
  await openRoutes(tester);
  await tapText(tester, 'Lisää uusi reitti');
  await waitFor(tester, find.text('Uusi reitti'));
  await tester.enterText(_dialogField('Nimi'), name);
  await tester.enterText(_dialogField('Lähtöpaikka'), from);
  await tester.enterText(_dialogField('Määränpää'), to);
  await tester.enterText(_dialogField('Matkan pituus (km)'), '$km');
  await tester.tap(find.widgetWithText(FilledButton, 'Tallenna'));
  await settle(tester);
}

Future<void> openAddRouteDialog(WidgetTester tester) async {
  await openRoutes(tester);
  await tapText(tester, 'Lisää uusi reitti');
  await waitFor(tester, find.text('Uusi reitti'));
}

Future<void> swipeLeft(WidgetTester tester, String text) async {
  await tester.drag(find.text(text), const Offset(-500, 0));
  await settle(tester);
}

Future<void> swipeRight(WidgetTester tester, String text) async {
  await tester.drag(find.text(text), const Offset(500, 0));
  await settle(tester);
}

Future<void> tapDialogButton(WidgetTester tester, String label) async {
  // find.widgetWithText matches by exact type; ButtonStyleButton is
  // abstract, so match its subtypes (FilledButton/TextButton/…) instead.
  final btn = find.ancestor(
    of: find.text(label),
    matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
  );
  if (btn.evaluate().isNotEmpty) {
    await tester.tap(btn.first);
  } else {
    await tester.tap(find.text(label).first);
  }
  await settle(tester);
}

/// Put the app in the signed-in-to-Google state without a real OAuth flow.
void signInToGoogle() {
  _fakeSheets.signedIn = true;
}

/// Make the next spreadsheet resolve behave as if the stored `sheet_id` is
/// no longer reachable — the state every pre-`drive.file` install upgrades
/// into.
void denySpreadsheetAccess() {
  _fakeSheets.accessDenied = true;
}

Future<void> syncToSheets(WidgetTester tester) async {
  // The AppBar sync button and the StatusChipRow's "unsynced" chip both
  // use Symbols.cloud_upload, so find.byIcon is ambiguous. Target the
  // AppBar button via its unique tooltip.
  await tester.tap(find.byTooltip('Synkronoi Sheetsiin'));
  await pumpFor(tester, 800); // transient SnackBar
}

Future<void> openPdfExport(WidgetTester tester) async {
  await tester.tap(find.byTooltip('Vie PDF-raportti'));
  await settle(tester);
  await waitFor(tester, find.text('Luo PDF'));
}

String _finnishDate(DateTime d) => '${d.day}.${d.month}.${d.year}';

/// Worked out here from the calendar rather than by asking the app, so the
/// assertion cannot agree with a wrong implementation by construction.
Future<void> expectPdfExportStartsOnLastWorkingDayOfLastMonth(
  WidgetTester tester,
) async {
  final now = DateTime.now();
  var day = DateTime(now.year, now.month, 0);
  while (day.weekday == DateTime.saturday || day.weekday == DateTime.sunday) {
    day = DateTime(day.year, day.month, day.day - 1);
  }
  final start = find.text(_finnishDate(day));
  await waitFor(tester, start);
  expect(
    start,
    findsOneWidget,
    reason:
        'the PDF export should start on ${_finnishDate(day)}, the last '
        'working day of last month',
  );
}

Future<void> expectPdfExportEndsOnLastDayOfThisMonth(
  WidgetTester tester,
) async {
  final now = DateTime.now();
  final last = DateTime(now.year, now.month + 1, 0);
  final end = find.text(_finnishDate(last));
  await waitFor(tester, end);
  expect(
    end,
    findsOneWidget,
    reason:
        'the PDF export should end on ${_finnishDate(last)}, the last '
        'day of this month',
  );
}

Future<void> exportCsv(WidgetTester tester) async {
  await tester.tap(find.byIcon(Symbols.table_chart));
  await settle(tester);
  await waitFor(tester, find.text('Avaa sovelluksessa'));
}

Future<void> expectFileOpened(WidgetTester tester) async {
  final deadline = DateTime.now().add(const Duration(seconds: 4));
  while (DateTime.now().isBefore(deadline)) {
    if (_fakeFileOpener.openedPath != null) break;
    await tester.pump(const Duration(milliseconds: 100));
  }
  expect(_fakeFileOpener.openedPath, isNotNull);
  expect(_fakeFileOpener.openedPath, endsWith('.csv'));
}

/// Flip the SwitchListTile whose title is [label]. Tapping the title works
/// on a SwitchListTile and needs no knowledge of where the switch itself
/// sits, so this stays honest about what a driver actually does.
///
/// Goes through [tapText] rather than tapping the title directly: the
/// switches live at the tail of the Settings form, where a title can be
/// built into the ListView's cache extent and still sit under the bottom
/// nav bar. Tapping it there hits the nav bar instead, and the toggle
/// silently never flips — which is exactly what one extra row above the
/// Virheloki switch did.
Future<void> toggleSwitch(WidgetTester tester, String label) async {
  final title = find.text(label);
  await waitFor(tester, title);
  await tapText(tester, label);
}

Future<void> toggleDebugLogging(WidgetTester tester) async {
  await toggleSwitch(tester, 'Virheloki');
}

// ─── Draft helpers ─────────────────────────────────────────────────────────

/// Insert a draft (incomplete) leg directly into the on-device database.
/// This simulates a trip that was started but never finished (abandoned).
/// Uses [date] (yyyy-MM-dd) so callers can control whether the leg appears
/// on today's timeline or only in history.
Future<TripLeg> createDraftLeg({
  required String startLocation,
  required int startOdometer,
  String? endLocation,
  String? routeDescription,
  String date = '2026-05-18',
}) async {
  final leg = TripLeg(
    date: date,
    legOrder: 1,
    startTime: DateTime(2026, 5, 18, 8, 0),
    startOdometer: startOdometer,
    startLocation: startLocation,
    endLocation: endLocation ?? '',
    endOdometer: null,
    routeDescription: routeDescription,
    driver: 'Testikuljettaja',
  );
  return await DatabaseService.insertTripLeg(leg);
}

/// Record the outbound half of a trip that started [hoursAgo] hours ago and
/// is still away from home — the state a driver is in on the morning of day
/// two of an overnight työmatka.
///
/// Seeded straight into the database rather than driven through the UI
/// because the app clock is real: a scenario cannot wait a day. The times are
/// relative to now so the travel-day arithmetic is the same whenever CI runs.
Future<TripLeg> seedOutboundLeg(
  WidgetTester tester, {
  required int hoursAgo,
  required String destination,
}) async {
  final departure = DateTime.now().subtract(Duration(hours: hoursAgo));
  final arrival = departure.add(const Duration(hours: 3));
  final date =
      '${departure.year.toString().padLeft(4, '0')}-'
      '${departure.month.toString().padLeft(2, '0')}-'
      '${departure.day.toString().padLeft(2, '0')}';

  final leg = TripLeg(
    date: date,
    legOrder: 1,
    startTime: departure,
    endTime: arrival,
    startOdometer: 1000,
    endOdometer: 1054,
    startLocation: 'Koti',
    endLocation: destination,
    kmDriven: 54,
    routeDescription: 'Töihin',
    driver: 'Testikuljettaja',
  );
  final saved = await DatabaseService.insertTripLeg(leg);
  await settle(tester);
  return saved;
}

/// Assert how many full (kokopäiväraha) and half (osapäiväraha) allowances
/// the finished trip earned, reading the allowance table directly.
///
/// The table is the source of truth precisely because a travel day can fall
/// on a date with no legs, so there is nothing on screen to assert against
/// for the middle day of a long trip.
Future<void> expectDailyAllowances(
  WidgetTester tester, {
  required int full,
  required int half,
}) async {
  var allowances = <DailyAllowance>[];
  for (var i = 0; i < 30; i++) {
    allowances = await DatabaseService.getAllDailyAllowances();
    final f = allowances.where((a) => a.isFull).length;
    final h = allowances.where((a) => a.isHalf).length;
    if (f == full && h == half) return;
    await tester.pump(const Duration(milliseconds: 100));
  }
  final found = allowances.map((a) => a.toString()).join(", ");
  expect(
    allowances.where((a) => a.isFull).length,
    full,
    reason: "expected $full full allowance(s), got: $found",
  );
  expect(
    allowances.where((a) => a.isHalf).length,
    half,
    reason: "expected $half half allowance(s), got: $found",
  );
}

// ─── CSV content verification ──────────────────────────────────────────────

/// Read the last exported CSV file and assert it contains no data rows
/// (only the UTF-8 BOM + header line). Used to verify drafts are filtered
/// from exports.
Future<void> expectCsvHasOnlyHeaderRow(WidgetTester tester) async {
  final path = _fakeFileOpener.openedPath;
  expect(path, isNotNull, reason: 'No exported file was opened');
  final content = await File(path!).readAsString();
  // Split by CRLF (RFC 4180), filter out empty trailing lines.
  final lines = content
      .split('\r\n')
      .where((l) => l.trim().isNotEmpty)
      .toList();
  expect(lines.length, 1, reason: 'Expected only header row, got:\n$content');
}

/// Assert the exported CSV pays out exactly what the allowance table says
/// the trip earned, and that every travel day is named in it.
///
/// The regression this guards is silent and expensive: a travel day in the
/// middle of a trip has no leg, so an export built from legs alone simply
/// leaves it out — and the driver under-reports their päivärahat without any
/// visible sign that a day is missing.
Future<void> expectCsvPaysEveryTravelDay(WidgetTester tester) async {
  final path = _fakeFileOpener.openedPath;
  expect(path, isNotNull, reason: 'No exported file was opened');
  final content = await File(path!).readAsString();
  final rows = content
      .split('\r\n')
      .where((l) => l.trim().isNotEmpty)
      .skip(1) // header
      .map((l) => l.split(','))
      .toList();

  const dateColumn = 0;
  const allowanceColumn = 13;

  final allowances = await DatabaseService.getAllDailyAllowances();
  expect(
    allowances,
    isNotEmpty,
    reason: 'the trip earned no päiväraha, so this proves nothing',
  );

  final exported = rows.fold<double>(
    0,
    (sum, r) => sum + (double.tryParse(r[allowanceColumn]) ?? 0),
  );
  final earned = allowances.fold<double>(0, (sum, a) => sum + a.amount);
  expect(
    exported,
    closeTo(earned, 0.001),
    reason: 'CSV pays $exported € but the trip earned $earned €\n$content',
  );

  final datesInFile = rows.map((r) => r[dateColumn]).toSet();
  for (final allowance in allowances) {
    expect(
      datesInFile,
      contains(allowance.date),
      reason: 'travel day ${allowance.date} is missing from the CSV\n$content',
    );
  }
}

// ─── Car-Bluetooth reminder ───────────────────────────────────────────────

/// Pretend the phone is already paired with [name]. Pairing happens in
/// Android's own settings in real life; the app only reads the list back.
void addPairedDevice(String name) {
  _fakeBluetooth.paired.add(
    PairedDevice(
      address: '00:11:22:33:44:${(_fakeBluetooth.paired.length + 10)}',
      name: name,
    ),
  );
}

Finder get _bluetoothDeviceDropdown =>
    find.byKey(const ValueKey('bluetooth_trigger_device'));

/// Pick [label] in Settings → Muistutus Bluetoothista. "Ei käytössä" is the
/// off item, so the same step covers switching the reminders back off.
Future<void> chooseReminderDevice(WidgetTester tester, String label) async {
  await scrollIntoView(tester, _bluetoothDeviceDropdown);
  await waitFor(tester, _bluetoothDeviceDropdown);
  await tester.tap(_bluetoothDeviceDropdown);
  await settle(tester);
  // The menu renders a second copy of the selected item's text over the
  // field, so take the last match: the one inside the open menu.
  final option = find.text(label);
  await waitFor(tester, option);
  await tester.tap(option.last);
  await settle(tester);
}

/// Forget what the app last told the native side about an open trip, so a
/// scenario can check that the next load re-asserts it. Stands in for the
/// app being killed mid-trip and the stored flag going stale.
void forgetMirroredTripState() {
  _fakeBluetooth.tripActive = null;
  _fakeBluetooth.homeArrivalAt = null;
  _fakeBluetooth.firstDepartureAt = null;
}

/// Assert whether the native car-Bluetooth receiver would read the driver as
/// having set off today. Before the first trip it may silence an afternoon
/// "Aloititko ajon?" at home; after it, it must not.
void expectMirroredDepartedToday(bool expected) {
  final at = _fakeBluetooth.firstDepartureAt;
  final now = DateTime.now();
  final today =
      at != null &&
      at.year == now.year &&
      at.month == now.month &&
      at.day == now.day;
  expect(
    today,
    expected,
    reason: expected
        ? 'the car reminder was not told the driver left today (last told: '
              '$at), so an afternoon at home could silence a real work drive'
        : 'the car reminder thinks the driver already left today ($at), so '
              'a home-office afternoon would still prompt "Aloititko ajon?"',
  );
}

/// Assert where the native car-Bluetooth receiver thinks home is; pass two
/// nulls to assert it has not been told.
void expectMirroredHome(double? latitude, double? longitude) {
  final home = _fakeBluetooth.home;
  if (latitude == null || longitude == null) {
    expect(
      home,
      isNull,
      reason:
          'the car reminder was given a home ($home) with no known '
          'location to take it from',
    );
    return;
  }
  expect(
    home,
    isNotNull,
    reason:
        'the car reminder was not told where home is, so it can never '
        'tell a home-office afternoon from a drive',
  );
  expect(home!.latitude, closeTo(latitude, 1e-9));
  expect(home.longitude, closeTo(longitude, 1e-9));
}

/// Assert whether the native car-Bluetooth receiver would read the driver as
/// home for the day — the thing that silences "Aloititko ajon?" for the
/// free-time drives after the last work leg.
void expectMirroredHomeToday(bool expected) {
  final at = _fakeBluetooth.homeArrivalAt;
  final now = DateTime.now();
  final today =
      at != null &&
      at.year == now.year &&
      at.month == now.month &&
      at.day == now.day;
  expect(
    today,
    expected,
    reason: expected
        ? 'the car reminder was not told the driver is home (last told: '
              '$at), so every free-time drive tonight would prompt '
              '"Aloititko ajon?"'
        : 'the car reminder thinks the driver is home ($at), so the next '
              'work drive today would go unprompted',
  );
}

/// Assert what the native car-Bluetooth receiver would read when the car
/// connects or disconnects. It runs with no Flutter engine and no database,
/// so this flag is the only thing telling it whether a trip is already open.
void expectMirroredTripActive(bool expected) {
  expect(
    _fakeBluetooth.tripActive,
    expected,
    reason: expected
        ? 'the car reminder was not told a trip is in progress, so '
              'connecting the car would prompt "Aloititko ajon?" again'
        : 'the car reminder still thinks a trip is in progress, so '
              'disconnecting the car would prompt "Päättyikö ajo?" for a '
              'trip that is already closed',
  );
}

/// Assert that the car reminder has been told the vehicle is moving.
///
/// This is what stops a Bluetooth dropout mid-drive being read as an
/// arrival: the native receiver has no GPS of its own, so without this
/// mirror every disconnect during an open trip prompts "Päättyikö ajo?".
void expectCarMovementEvidence(bool expected) {
  final at = _fakeBluetooth.drivingEvidenceAt;
  if (expected) {
    expect(
      at,
      isNotNull,
      reason:
          'the car reminder was never told the vehicle was moving, so a '
          'Bluetooth dropout mid-drive would prompt "Päättyikö ajo?"',
    );
    return;
  }
  expect(
    at,
    isNull,
    reason:
        'the car reminder is still holding movement evidence ($at); stale '
        'evidence would silence the disconnect prompt on the next drive',
  );
}

/// Assert the app's own arrival reminder took the car's disconnect prompt
/// down. Both ask whether the driver has arrived, and two notifications for
/// one question is the nagging the reminder is meant to remove.
void expectCarStopPromptDismissed() {
  expect(
    _fakeNotification.cancelledIds,
    contains(NotificationService.carStopPromptId),
    reason:
        'showing "Oletko perillä?" left the car\'s "Päättyikö ajo?" in the '
        'shade, so the driver is asked the same question twice',
  );
}

/// Simulate the driver tapping a mileage button on a car reminder.
///
/// The tap arrives as an Activity intent extra rather than a notification
/// response — the prompt is posted by native code with no Flutter engine —
/// so the production path is: MainActivity holds it, TripNotifier collects
/// it on the next launch or resume. That collection is what this drives.
Future<void> tapCarMileageButton(WidgetTester tester, String action) async {
  _fakeBluetooth.pendingAction = action;
  final scopeContext = tester.element(find.byType(KilometrikorvausApp));
  final container = ProviderScope.containerOf(scopeContext, listen: false);
  // Deliberately NOT awaited, exactly as HomeScreen invokes it: the presenter
  // it dispatches to opens a modal dialog and does not return until the
  // driver answers it, so awaiting here would deadlock the scenario against
  // the dialog it is about to interact with.
  unawaited(container.read(tripProvider.notifier).consumeCarReminderAction());
  await settle(tester);
}

/// Fill in and confirm the start dialog the car's connect prompt opens.
/// The StartCard behind it carries an "Aloita ajo" button of its own, so the
/// tap is scoped to the dialog.
Future<void> fillStartDialog(WidgetTester tester, int odometer) async {
  final field = find.ancestor(
    of: find.text('Matkamittari lähdössä (km)'),
    matching: find.byType(TextField),
  );
  await waitFor(tester, field);
  await tester.enterText(field, '$odometer');
  final confirm = find.descendant(
    of: find.byType(AlertDialog),
    matching: find.widgetWithText(FilledButton, 'Aloita ajo'),
  );
  await waitFor(tester, confirm);
  await tester.tap(confirm.first);
  await settle(tester);
}

/// Assert which device is stored as the trigger, by name. The stored value is
/// an address, so this resolves it through the paired list — an address is
/// not something a scenario should have to know.
void expectReminderDevice(String? label) {
  final address = _fakeBluetooth.address;
  if (label == null) {
    expect(
      address,
      isNull,
      reason: 'expected no reminder device, but $address is stored',
    );
    return;
  }
  final device = _fakeBluetooth.paired.firstWhere(
    (d) => d.address == address,
    orElse: () => throw TestFailure(
      'stored trigger address $address matches no paired device',
    ),
  );
  expect(device.label, label);
}

// ─── Location dropdown (LocationAutocomplete) ─────────────────────────────

/// The [LocationAutocomplete] labelled [label]. Matched on the widget rather
/// than on its rendered label text: the field's own contents are rendered as
/// text too, so a plain text finder happily matches the wrong thing.
Finder _locationField(String label) => find.byWidgetPredicate(
  (w) => w is LocationAutocomplete && w.label == label,
  description: 'location field labelled "$label"',
);

/// Tap the dropdown's trailing arrow to open the option list.
///
/// The arrow is the whole point of the scenario: it used to be a bare icon
/// that only requested focus, so on a pre-filled field it did nothing
/// visible. It is now the DropdownMenu trailing button — the only
/// IconButton the field renders.
Future<void> openLocationDropdown(WidgetTester tester, String label) async {
  final field = _locationField(label);
  await waitFor(tester, field);
  final arrow = find.descendant(of: field, matching: find.byType(IconButton));
  expect(
    arrow,
    findsOneWidget,
    reason:
        'the "$label" dropdown has no trailing button to tap — '
        'LocationAutocomplete changed and the harness needs updating',
  );
  await tester.tap(arrow);
  await settle(tester);
}

/// Pick [value] from the open option list. Scoped to the menu entry so it
/// cannot match the same text sitting in a field behind the menu.
Future<void> pickLocationOption(WidgetTester tester, String value) async {
  final option = find.widgetWithText(MenuItemButton, value);
  await waitFor(tester, option);
  await tester.tap(option.first);
  await settle(tester);
}

/// Assert the location field labelled [label] now holds [value].
Future<void> expectLocationFieldValue(
  WidgetTester tester,
  String label,
  String value,
) async {
  final field = _locationField(label);
  await waitFor(tester, field);
  final input = find.descendant(of: field, matching: find.byType(TextField));
  expect(tester.widget<TextField>(input.first).controller?.text, value);
}

// ─── Bottom "Olen perillä" button ─────────────────────────────────────────

/// Taps the bottom-anchored "Olen perillä" FilledButton (the second one in
/// tree order during active driving). The in-card CTA comes first; the
/// bottom duplicate is last.
Future<void> tapBottomArriveButton(WidgetTester tester) async {
  await settle(tester);
  await waitFor(tester, find.widgetWithText(FilledButton, 'Olen perillä'));
  final buttons = find.widgetWithText(FilledButton, 'Olen perillä');
  await tester.tap(buttons.last);
  await settle(tester);
}

// ─── StartCard odometer field value verification ───────────────────────────

/// Asserts the StartCard's odometer TextField on the home screen holds
/// [value]. Used after completing a trip to confirm the field pre-fills
/// from the last leg's end odometer.
Future<void> expectOdometerFieldValue(WidgetTester tester, int value) async {
  await waitFor(tester, _odometerField);
  final tf = tester.widget<TextField>(_odometerField);
  expect(tf.controller?.text, value.toString());
}

// ─── Arrival dialog odometer field value verification ──────────────────────

/// Asserts the arrival dialog's odometer TextField holds [value].
/// Used to verify the dialog pre-fills the expected end odometer for
/// route-based trips.
Future<void> expectArrivalOdometerFieldValue(
  WidgetTester tester,
  int value,
) async {
  await waitFor(tester, _arrivalOdoField);
  final tf = tester.widget<TextField>(_arrivalOdoField);
  expect(tf.controller?.text, value.toString());
}

// ─── Activity recognition & reminder backstop ──────────────────────────────

/// Push a synthetic activity event into the stream the running
/// [BackgroundService] is subscribed to. Accepts the lowercase string form
/// used in scenarios (`'in_vehicle'`, `'on_foot'`, `'still'`, …).
Future<void> pushActivity(WidgetTester tester, String activity) async {
  final mapped = switch (activity) {
    'in_vehicle' => DrivingActivity.inVehicle,
    'on_bicycle' => DrivingActivity.onBicycle,
    'walking' => DrivingActivity.walking,
    'running' => DrivingActivity.running,
    'still' => DrivingActivity.still,
    'unknown' => DrivingActivity.unknown,
    _ => throw ArgumentError('Unknown activity: $activity'),
  };
  _fakeActivity.push(mapped);
  // Let the BackgroundService stream listener record the update before
  // the scenario advances to the next step.
  await tester.pump(const Duration(milliseconds: 50));
}

/// Pump real time forward past whichever reminder duration is currently
/// scheduled — the long first-tick deferral (`_testFirstReminderDuration`)
/// or the short steady-state poll (`_testReminderDuration`) — giving the
/// in-process Timer a chance to fire and the resulting notification call to
/// land. 2400ms clears the 1800ms first tick with ~600ms of listener slack.
Future<void> waitForReminderBackstop(WidgetTester tester) async {
  await pumpFor(tester, 2400);
}

/// Push the first-reminder deferral far beyond any pump a scenario performs,
/// so "the first reminder is held back" can be asserted by pumping the normal
/// backstop and seeing nothing fire — without depending on a tight wall-clock
/// margin between a short pump and the timer (flaky under the real-time test
/// binding, especially on a slow host). Call before starting the trip.
void deferFirstReminderFarOut() {
  _testBackgroundService?.debugSetFirstReminderDuration(
    const Duration(seconds: 60),
  );
}

/// Simulate the live [LocationService]'s 30-second proximity Timer deciding
/// "we have arrived". Invokes whatever callback BackgroundService registered
/// with `startMonitoringDestination`, exercising the trip-active gate that
/// prevents post-arrival reminders — and only that gate: the decision itself
/// is what [driverReachesDestination] covers.
Future<void> simulateArrivalReported(WidgetTester tester) async {
  await _fakeLocation.triggerNearHome();
  await tester.pump(const Duration(milliseconds: 50));
}

/// Bring the stand-down deadline within reach and pump past it.
///
/// The delay is shortened here rather than at construction because the clock
/// starts when the trip does, and `startTrip` burns seconds of real time
/// settling the UI before a scenario gets to say this — a delay short enough
/// to reach inside a pump would already have expired. It is put back
/// afterwards so a scenario that goes on to put the driver back in the
/// vehicle does not immediately stand down again.
Future<void> waitForSensorStandDown(WidgetTester tester) async {
  final bg = _testBackgroundService;
  bg?.debugSetSensorStandDownDelay(const Duration(milliseconds: 400));
  await pumpFor(tester, 1600);
  bg?.debugSetSensorStandDownDelay(const Duration(seconds: 60));
}

/// Let the sensor watchdog tick. It has to see the trip's location hold
/// ownerless TWICE in a row before it acts (an ordinary teardown in flight
/// must not look like a leak), so the pump covers several intervals.
///
/// Same reasoning as [waitForSensorStandDown] for shrinking the interval
/// here rather than building the service with a short one: the timer is
/// armed when the trip starts, and `startTrip` spends seconds of real wall
/// time pumping the UI before the scenario reaches this step.
Future<void> waitForSensorWatchdog(WidgetTester tester) async {
  final bg = _testBackgroundService;
  bg?.debugSetSensorWatchdogInterval(const Duration(milliseconds: 300));
  await pumpFor(tester, 1500);
  bg?.debugSetSensorWatchdogInterval(const Duration(seconds: 60));
}

/// Make the driving-notification cancel throw on the next trip teardown.
void failDrivingNotificationCancel() {
  _fakeNotification.failCancelDrivingNotification = true;
}

/// Make the next attempt to close the trip's position stream throw, leaving
/// the stream open — the leak the watchdog exists for.
void failNextStopMonitoring() {
  _fakeLocation.failNextStop = true;
}

/// End the running trip the way it ends when nobody is looking: the arrival
/// notification's "Olen perillä" fires with no screen registered to host the
/// mileage dialog, so TripNotifier records the estimated odometer and closes
/// the leg itself.
///
/// This is the shape of the battery bug in issue #91 — the trip-state change
/// that starts the home screen's position watch lands while the app is in
/// the background, where nothing will ever stop it again.
Future<void> endTripInBackground(WidgetTester tester) async {
  final scopeContext = tester.element(find.byType(KilometrikorvausApp));
  final container = ProviderScope.containerOf(scopeContext, listen: false);
  container.read(tripProvider.notifier).setArrivalPresenter(null);
  await tapArrivalAction(tester);
  await pumpFor(tester, 400);
}

/// Give whatever the last step kicked off — a stand-down, a re-arm, a trip
/// teardown — time to reach the location service before asserting on it.
/// All three are async and none of them is awaited by the caller that
/// triggers them, exactly as in production.
Future<void> _settleLocationWork(WidgetTester tester) async {
  await pumpFor(tester, 400);
}

Future<void> expectTrackingLocationForTrip(WidgetTester tester) async {
  await _settleLocationWork(tester);
  expect(
    _fakeLocation.tripTrackingOpen,
    isTrue,
    reason:
        "Expected the trip's position stream (the location foreground "
        'service) to be open.',
  );
}

Future<void> expectTrackingLocationOnlyForHomeScreen(
  WidgetTester tester,
) async {
  await _settleLocationWork(tester);
  expect(
    _fakeLocation.tripTrackingOpen,
    isFalse,
    reason:
        "Expected the trip's position stream to be down — its foreground "
        'service and wake lock cost battery for as long as it is up.',
  );
  expect(
    _fakeLocation.idleWatchOpen,
    isTrue,
    reason:
        'Expected the cheap home-screen watch to be following the driver '
        'instead.',
  );
}

Future<void> expectNotTrackingLocation(WidgetTester tester) async {
  await _settleLocationWork(tester);
  expect(
    _fakeLocation.locationRequestOpen,
    isFalse,
    reason:
        'Expected no location request at all: trip stream open='
        '${_fakeLocation.tripTrackingOpen}, home-screen watch open='
        '${_fakeLocation.idleWatchOpen}.',
  );
}

void expectNoWatchOpenedOnTopOfTheTrip() {
  expect(
    _fakeLocation.idleWatchOverlappedTrip,
    isFalse,
    reason:
        'The home-screen watch was opened while the trip stream was still '
        'up. geolocator would hand it the trip\'s own platform request — '
        'foreground service, wake lock and all — and keep that alive after '
        'the trip ended (issue #91).',
  );
}

/// What Settings → Vianmääritys would be showing right now: every platform
/// subscription the app holds, named. The scenarios assert on this rather
/// than on the rendered tile so a diagnostic can be checked from anywhere in
/// the app, not only with Settings on screen.
String sensorDiagnosticsSummary() => SensorRegistry().summary();

void expectSensorDiagnosticsShow(String text) {
  expect(
    sensorDiagnosticsSummary(),
    contains(text),
    reason:
        'Expected the sensor diagnostics to name "$text". They say: '
        '"${sensorDiagnosticsSummary()}".',
  );
}

void expectSensorDiagnosticsDoNotShow(String text) {
  expect(
    sensorDiagnosticsSummary(),
    isNot(contains(text)),
    reason:
        'Expected the sensor diagnostics NOT to name "$text". They say: '
        '"${sensorDiagnosticsSummary()}".',
  );
}

void expectNothingHeld() {
  expect(
    SensorRegistry().anythingHeld,
    isFalse,
    reason:
        'Expected the app to be holding no sensors at all. It holds: '
        '"${sensorDiagnosticsSummary()}".',
  );
}

/// Make the next GPS fix take [delay] to arrive, the way a cold start on a
/// real phone does. Used to prove that startup work behind the position
/// resolve — the update check that draws the home banner — does not wait on
/// it.
void setSlowFirstGpsFix(Duration delay) {
  _pendingFixDelay = delay;
  _fakeLocation.fixDelay = delay;
}

/// Flip the fake [LocationService] into "permission granted" so
/// `BackgroundService.onDrivingStarted` actually wires up the proximity
/// callback. Default for all scenarios is `false` — opt in only where
/// the scenario depends on the proximity path running.
void grantLocationPermission() {
  _fakeLocation.permissionGranted = true;
}

void expectArrivalReminderShownCount(int expected) {
  expect(
    _fakeNotification.arrivalReminderShownCount,
    expected,
    reason:
        'Expected showArrivalReminder to be called $expected time(s), '
        'but was called ${_fakeNotification.arrivalReminderShownCount} '
        'time(s).',
  );
}

void expectArrivalReminderShownAtLeastOnce() {
  expect(
    _fakeNotification.arrivalReminderShownCount,
    greaterThanOrEqualTo(1),
    reason:
        'Expected the arrival reminder to fire at least once, '
        'but showArrivalReminder was never called.',
  );
}

void expectReminderDismissed() {
  // Both the visible "Oletko perillä?" (id 2) AND the platform backstop
  // "Vieläkö ajat?" (id 3) must be cancelled: whichever of the two is on
  // screen, the tap has to take it down. Cancelling only id 2 was the bug
  // that left a fired backstop up no matter how often "Ajan yhä" was hit.
  expect(
    _fakeNotification.cancelledIds,
    containsAll([
      NotificationService.arrivalReminderId,
      NotificationService.scheduledReminderId,
    ]),
    reason:
        'Expected tapping "Ajan yhä" to cancel both reminder notifications '
        '(ids ${NotificationService.arrivalReminderId} and '
        '${NotificationService.scheduledReminderId}), but the background '
        'handler cancelled only ${_fakeNotification.cancelledIds}.',
  );
}

// ─── Update check ──────────────────────────────────────────────────────────

/// Configure what the fake [UpdateService] returns on the next check.
/// `mode` is a short keyword from the scenario:
///   - 'up_to_date'        → checkForUpdate returns null.
///   - 'update_available'  → checkForUpdate returns a synthetic UpdateInfo
///     with a buildNumber strictly greater than the running app's, so
///     UpdateCheckNotifier surfaces it as "update available".
void setUpdateServiceMode(String mode) {
  _pendingUpdateMode = mode;
  _applyUpdateServiceMode(mode);
}

void _applyUpdateServiceMode(String mode) {
  switch (mode) {
    case 'up_to_date':
      _fakeUpdate.mockUpdate = null;
      break;
    case 'update_available':
      _fakeUpdate.mockUpdate = UpdateInfo(
        buildNumber: 99999,
        version: '99.0.0',
        apkUrl: 'https://example.invalid/app-release.apk',
        publishedAt: DateTime(2099, 1, 1),
      );
      break;
    default:
      throw ArgumentError('Unknown update mode: \$mode');
  }
}

/// Arm the fake update service so the next `downloadAndInstall` reports
/// progress and then parks, leaving the in-app "Ladataan…" indicator on
/// screen until [releaseHeldUpdateDownload] completes it.
void holdUpdateDownloadOpen() {
  _fakeUpdate.downloadGate = Completer<void>();
}

/// Complete a held download (see [holdUpdateDownloadOpen]) so the install
/// flow's `finally` clears the progress state, then settle the UI back to
/// the install button.
Future<void> releaseHeldUpdateDownload(WidgetTester tester) async {
  _fakeUpdate.downloadGate?.complete();
  _fakeUpdate.downloadGate = null;
  await settle(tester);
}

/// Manually re-run [updateCheckProvider]'s check, using whatever the
/// fake service is currently configured to return. The HomeScreen
/// postFrame already fires a check during launchApp, but at that
/// moment the scenario hasn't yet had a chance to call
/// [setUpdateServiceMode] — so the on-startup check sees the default
/// (null) and the banner stays hidden. This helper lets the
/// "When the app checks for updates" step explicitly re-run the check
/// after the fake has been configured.
Future<void> triggerUpdateCheck(WidgetTester tester) async {
  // `ProviderScope.containerOf` walks UP from the given context looking
  // for an `UncontrolledProviderScope` ancestor — which `ProviderScope`
  // builds as its CHILD. Passing the ProviderScope's own element finds
  // nothing and throws "No ProviderScope found". Use an inner widget's
  // context instead.
  final scopeContext = tester.element(find.byType(KilometrikorvausApp));
  final container = ProviderScope.containerOf(scopeContext, listen: false);
  await container.read(updateCheckProvider.notifier).check();
  await settle(tester);
}

/// Simulates the user tapping the "Olen perillä" action button on the
/// driving notification. Mirrors the production path
/// `_arrivedActionId` → `ns.onArrived` → `bg.onArrived`, by invoking
/// `bg.onArrived` on the live test BackgroundService.
Future<void> tapArrivalAction(WidgetTester tester) async {
  final bg = _testBackgroundService;
  expect(
    bg,
    isNotNull,
    reason: 'No test BackgroundService is registered — was launchApp() called?',
  );
  bg!.onArrived?.call();
  await settle(tester);
}

/// Drops TripNotifier's in-memory state to simulate the cold-launch race
/// where `flushPendingLaunchAction` invokes the arrival callback before
/// HomeScreen's startup `load()` has hydrated state.activeLeg from the DB.
Future<void> clearInMemoryTripState(WidgetTester tester) async {
  final scopeContext = tester.element(find.byType(KilometrikorvausApp));
  final container = ProviderScope.containerOf(scopeContext, listen: false);
  container.read(tripProvider.notifier).clearInMemoryStateForTesting();
  await tester.pump();
}

/// Simulates the user locking the screen mid-drive, driving the same
/// `AppLifecycleState.paused` path as production via
/// `TripNotifier.onAppBackgrounded`.
///
/// This is the state issue #77 is about: on a real phone everything the
/// arrival-reminder gate consults used to stop being fed here, because the
/// position stream had no foreground service behind it. The scenarios that
/// use this step assert the trip keeps consuming position fixes — and so
/// keeps suppressing "Oletko perillä?" — after the app is backgrounded.
Future<void> appIsBackgrounded(WidgetTester tester) async {
  final scopeContext = tester.element(find.byType(KilometrikorvausApp));
  final container = ProviderScope.containerOf(scopeContext, listen: false);
  container.read(tripProvider.notifier).onAppBackgrounded();
  // Mirrors HomeScreen.didChangeAppLifecycleState: position updates stop
  // while nobody is looking at them.
  container.read(currentPositionProvider.notifier).onAppBackgrounded();
  await settle(tester);
}

/// Simulates the app returning to the foreground (e.g. the user reopening it
/// from the driving notification), driving the same `AppLifecycleState.resumed`
/// path as production by invoking `TripNotifier.onAppForegrounded`.
Future<void> appReturnsToForeground(WidgetTester tester) async {
  final scopeContext = tester.element(find.byType(KilometrikorvausApp));
  final container = ProviderScope.containerOf(scopeContext, listen: false);
  await container.read(tripProvider.notifier).onAppForegrounded();
  // Mirrors HomeScreen.didChangeAppLifecycleState: the driver has moved
  // while the app was away, so the position is re-resolved on the way back.
  final position = container.read(currentPositionProvider.notifier);
  position.onAppForegrounded();
  await position.refresh();
  if (container.read(tripProvider).activeLeg == null) position.startIdleWatch();
  await settle(tester);
}

/// Simulates the user tapping the "Ajan yhä" action button on the
/// arrival-reminder notification by invoking the real BACKGROUND-isolate
/// handler ([handleStillDrivingBackgroundAction]) against the same
/// [ReminderStore] the running BackgroundService polls.
///
/// On Android a `showsUserInterface: false` action is ALWAYS delivered to
/// the background isolate — even with the app in the foreground — so this
/// is the production path, full stop. The previous harness fed the tap
/// through the foreground dispatch (`debugHandleResponse`), a route a real
/// device never takes for this action; the suite stayed green while the
/// reminder kept re-appearing on the phone.
///
/// `snooze` defaults to a sub-poll duration so the existing
/// "snoozes-then-re-asks" scenarios can observe the re-ask within one pump;
/// the long-snooze step passes a far-out value to assert sustained silence.
Future<void> tapStillDrivingAction(
  WidgetTester tester, {
  Duration snooze = const Duration(milliseconds: 300),
}) async {
  await handleStillDrivingBackgroundAction(
    const NotificationResponse(
      notificationResponseType:
          NotificationResponseType.selectedNotificationAction,
      actionId: NotificationService.stillDrivingActionId,
    ),
    cancel: (id) async => _fakeNotification.cancelledIds.add(id),
    store: _testReminderStore,
    scheduleBackstop: (destination, triggerTime) async {},
    snoozeDuration: snooze,
  );
  // Let the poll's next tick observe the persisted snooze before the next
  // scenario step runs.
  await tester.pump(const Duration(milliseconds: 50));
}

/// Stretches the running BackgroundService's in-vehicle recency window far
/// beyond the scenario's pump budget (see the feature step
/// "the in-vehicle recency window is long").
void setLongInVehicleRecencyWindow() {
  _testBackgroundService?.debugSetInVehicleRecencyWindow(
    const Duration(seconds: 60),
  );
}
