package fi.lpalokan.kilometrikorvaus

import android.content.Context
import android.content.SharedPreferences

/**
 * Where the driver's chosen car lives, and whether a trip is open.
 *
 * Its own SharedPreferences file rather than the app's SQLite settings or the
 * `shared_preferences` plugin's store: [CarBluetoothReceiver] reads this with
 * no Flutter engine running and no database open, so it has to be something
 * plain Android can read on a cold start — and it must not depend on the
 * internal key format of a Dart plugin.
 */
object BluetoothTriggerStore {
    private const val FILE = "car_bluetooth_trigger"
    private const val KEY_ADDRESS = "trigger_address"
    private const val KEY_TRIP_ACTIVE = "trip_active"
    private const val KEY_DRIVING_EVIDENCE_AT = "driving_evidence_at"
    private const val KEY_HOME_ARRIVAL_AT = "home_arrival_at"
    private const val KEY_FIRST_DEPARTURE_AT = "first_departure_at"
    private const val KEY_START_DISMISSED_AT = "start_dismissed_at"
    private const val KEY_HOME_LAT = "home_lat"
    private const val KEY_HOME_LON = "home_lon"
    private const val KEY_HOME_RADIUS = "home_radius"

    /** The MAC address whose connect/disconnect prompts, or null when off. */
    fun triggerAddress(context: Context): String? =
        prefs(context).getString(KEY_ADDRESS, null)?.takeIf { it.isNotBlank() }

    /** Pass null to switch the reminders off. */
    fun setTriggerAddress(context: Context, address: String?) {
        val edit = prefs(context).edit()
        if (address.isNullOrBlank()) edit.remove(KEY_ADDRESS)
        else edit.putString(KEY_ADDRESS, address)
        edit.apply()
    }

    /**
     * Whether the app currently has a trip open. Mirrored here by Dart on
     * every start, arrival, cancel and load, because the receiver has no way
     * to ask. Defaults to false: a phone that has never run the app, or one
     * whose flag was lost, is better off prompting a start it does not need
     * than silently skipping one it does.
     */
    fun isTripActive(context: Context): Boolean =
        prefs(context).getBoolean(KEY_TRIP_ACTIVE, false)

    fun setTripActive(context: Context, active: Boolean) {
        prefs(context).edit().putBoolean(KEY_TRIP_ACTIVE, active).apply()
    }

    /**
     * Epoch millis of the last GPS fix at driving speed, or 0 when the app
     * has nothing to say — no trip, no location permission, or no fix yet.
     *
     * Mirrored here by the app's own movement signal (Dart-side
     * BackgroundService), throttled to a write every few seconds. It lets the
     * receiver tell a Bluetooth link dropping mid-drive from an ignition
     * switched off at the destination; without it every dropout during an
     * open trip looked like an arrival, which is a "Päättyikö ajo?" at road
     * speed.
     */
    fun drivingEvidenceAt(context: Context): Long =
        prefs(context).getLong(KEY_DRIVING_EVIDENCE_AT, 0L)

    /** Pass null when there is no evidence to offer. */
    fun setDrivingEvidenceAt(context: Context, millis: Long?) {
        val edit = prefs(context).edit()
        if (millis == null) edit.remove(KEY_DRIVING_EVIDENCE_AT)
        else edit.putLong(KEY_DRIVING_EVIDENCE_AT, millis)
        edit.apply()
    }

    /**
     * Epoch millis of the driver's latest arrival home today, or 0 when there
     * is none. Mirrored by Dart from today's legs; the receiver compares its
     * date with the clock, so yesterday's value simply stops counting.
     */
    fun homeArrivalAt(context: Context): Long =
        prefs(context).getLong(KEY_HOME_ARRIVAL_AT, 0L)

    /** Pass null when the driver has not been home today. */
    fun setHomeArrivalAt(context: Context, millis: Long?) {
        val edit = prefs(context).edit()
        if (millis == null) edit.remove(KEY_HOME_ARRIVAL_AT)
        else edit.putLong(KEY_HOME_ARRIVAL_AT, millis)
        edit.apply()
    }

    /**
     * Epoch millis of the first leg started today, or 0 when there is none.
     * Mirrored by Dart from today's legs; compared by date like
     * [homeArrivalAt].
     */
    fun firstDepartureAt(context: Context): Long =
        prefs(context).getLong(KEY_FIRST_DEPARTURE_AT, 0L)

    /** Pass null when no trip has been started today. */
    fun setFirstDepartureAt(context: Context, millis: Long?) {
        val edit = prefs(context).edit()
        if (millis == null) edit.remove(KEY_FIRST_DEPARTURE_AT)
        else edit.putLong(KEY_FIRST_DEPARTURE_AT, millis)
        edit.apply()
    }

    /**
     * Epoch millis of the driver's last "Ei tänään" tap, or 0. Written by
     * [NotTodayReceiver] with no Dart involved; compared by date, so it lifts
     * at midnight.
     */
    fun startDismissedAt(context: Context): Long =
        prefs(context).getLong(KEY_START_DISMISSED_AT, 0L)

    /** Pass null to lift the silence, e.g. when a trip is started anyway. */
    fun setStartDismissedAt(context: Context, millis: Long?) {
        val edit = prefs(context).edit()
        if (millis == null) edit.remove(KEY_START_DISMISSED_AT)
        else edit.putLong(KEY_START_DISMISSED_AT, millis)
        edit.apply()
    }

    /** The home zone the app last mirrored, or null when home is not known. */
    data class HomeZone(val latitude: Double, val longitude: Double, val radiusMeters: Double)

    fun homeZone(context: Context): HomeZone? {
        val p = prefs(context)
        if (!p.contains(KEY_HOME_LAT) || !p.contains(KEY_HOME_LON)) return null
        return HomeZone(
            Double.fromBits(p.getLong(KEY_HOME_LAT, 0L)),
            Double.fromBits(p.getLong(KEY_HOME_LON, 0L)),
            Double.fromBits(p.getLong(KEY_HOME_RADIUS, 200.0.toRawBits())),
        )
    }

    /** Pass null when home is not a known location. */
    fun setHomeZone(context: Context, zone: HomeZone?) {
        val edit = prefs(context).edit()
        if (zone == null) {
            edit.remove(KEY_HOME_LAT).remove(KEY_HOME_LON).remove(KEY_HOME_RADIUS)
        } else {
            // SharedPreferences has no double; the raw bits round-trip exactly.
            edit.putLong(KEY_HOME_LAT, zone.latitude.toRawBits())
                .putLong(KEY_HOME_LON, zone.longitude.toRawBits())
                .putLong(KEY_HOME_RADIUS, zone.radiusMeters.toRawBits())
        }
        edit.apply()
    }

    private fun prefs(context: Context): SharedPreferences =
        context.applicationContext.getSharedPreferences(FILE, Context.MODE_PRIVATE)
}
