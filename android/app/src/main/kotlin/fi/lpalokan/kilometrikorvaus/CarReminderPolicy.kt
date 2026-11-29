package fi.lpalokan.kilometrikorvaus

import java.util.Calendar

/** What the car's Bluetooth should prompt for, if anything. */
enum class CarReminder {
    /**
     * "Aloititko ajon?" — the car connected, no trip is open, the driver has
     * not yet come home for the day, has not said "Ei tänään", and is not
     * setting off from home on an afternoon with no trip logged.
     */
    START,

    /** "Päättyikö ajo?" — the car disconnected and a trip is still open. */
    STOP,
}

/**
 * Decides whether a car connect/disconnect is worth a notification.
 *
 * Kept free of every Android type on purpose: this is the whole of the
 * reminder's judgement, and [CarBluetoothReceiver] — which cannot be exercised
 * from the test suite, since there is no Bluetooth on an emulator — is left
 * with nothing but plumbing around it.
 *
 * Two things make a prompt noise rather than help:
 *
 *  - the driver already did it. Starting the car with a trip already running
 *    means they logged it before turning the key; shutting it off with no trip
 *    open means there is nothing to end. Either way the notification would ask
 *    for something already done.
 *  - it is the weekend. This is a work-mileage log, and a Saturday errand is
 *    not a työmatka. Prompting for one trains the driver to swipe the reminder
 *    away, which is how it comes to be ignored on the Monday that matters.
 *  - the driver is home for the day. The last leg home closes the work day,
 *    and every drive after it is free time — the same Saturday errand, on a
 *    Tuesday evening.
 *  - the driver said "Ei tänään". A home-office day or a day off is known in
 *    the morning, and every drive on it is free time.
 *  - it is a home-office afternoon: past [HOME_CHECK_FROM_HOUR], no trip
 *    logged today, and the phone is at home. Whoever has not left for work
 *    by then is not going, and the car is off on an errand.
 *  - the car is still moving. A head unit drops the link for reasons that
 *    have nothing to do with the ignition, and "Päättyikö ajo?" at 100 km/h
 *    is the same false prompt the app's own movement gate exists to prevent
 *    — so the same evidence gates this, mirrored across by the app.
 */
object CarReminderPolicy {

    /**
     * How recently the vehicle must have been measured at driving speed for
     * a disconnect to be read as interference rather than an arrival.
     *
     * Deliberately far shorter than the app's own five-minute movement
     * window. That window answers "has this trip been moving lately?" for a
     * poll that runs blind every five minutes; this answers "is the car
     * rolling *right now*?" at the instant the link dropped, and the two
     * cases it has to separate are seconds apart in evidence: a dropout
     * mid-drive leaves a fix from moments ago, while parking, stopping and
     * killing the ignition puts a good deal more than this between the last
     * fast fix and the disconnect.
     */
    const val MOVING_RECENCY_MS = 45_000L

    /**
     * From this local hour on, a start from home with no trip logged today
     * is read as a home-office day rather than a late commute.
     */
    const val HOME_CHECK_FROM_HOUR = 14

    /**
     * Metres beyond the home zone's own radius that still count as home. A
     * phone indoors or in a garage reports a looser fix than one on the
     * street; the same grace the app gives an arrival.
     */
    const val HOME_GRACE_METERS = 200.0

    /**
     * [connected] is true for ACTION_ACL_CONNECTED and false for
     * ACTION_ACL_DISCONNECTED; [dayOfWeek] is a [Calendar.DAY_OF_WEEK] value
     * in the device's own time zone. [millisSinceDrivingEvidence] is how long
     * ago the app last saw the vehicle at driving speed, or null when it has
     * nothing to offer — no location permission, no fix yet, or a build with
     * GPS unavailable. Null keeps the old behaviour rather than silencing the
     * reminder: a missing signal must not cost the driver a prompt.
     * [arrivedHomeToday] is whether a leg ending at home was logged earlier
     * on this same local day; it silences only the start prompt, because a
     * trip the driver does open after coming home still needs ending.
     * [dismissedToday] is whether the driver tapped "Ei tänään" on a start
     * prompt earlier on this local day; it too silences only the start.
     * [hourOfDay] (0–23, local), [departedToday] (a leg was started today)
     * and [atHome] (the phone's position against the home zone, null when
     * unknown) together make up the home-office afternoon check; an unknown
     * position keeps the prompt, by the same rule as a missing movement
     * signal.
     *
     * Null means "say nothing".
     */
    fun reminderFor(
        connected: Boolean,
        tripActive: Boolean,
        dayOfWeek: Int,
        millisSinceDrivingEvidence: Long? = null,
        arrivedHomeToday: Boolean = false,
        dismissedToday: Boolean = false,
        hourOfDay: Int = 0,
        departedToday: Boolean = false,
        atHome: Boolean? = null,
    ): CarReminder? {
        if (!isWorkday(dayOfWeek)) return null
        return when {
            connected && !tripActive ->
                if (arrivedHomeToday ||
                    dismissedToday ||
                    (homeCheckApplies(hourOfDay, departedToday) && atHome == true)
                ) {
                    null
                } else {
                    CarReminder.START
                }
            !connected && tripActive ->
                if (isStillMoving(millisSinceDrivingEvidence)) null else CarReminder.STOP
            else -> null
        }
    }

    /**
     * Whether the vehicle was moving too recently for this disconnect to be
     * an arrival.
     *
     * A negative age — a mirrored timestamp in the future, which means the
     * clock moved, not the car — is not treated as evidence of movement: the
     * standing rule here is that a prompt the driver does not need beats a
     * missing one they do.
     */
    fun isStillMoving(millisSinceDrivingEvidence: Long?): Boolean =
        millisSinceDrivingEvidence != null &&
            millisSinceDrivingEvidence >= 0L &&
            millisSinceDrivingEvidence < MOVING_RECENCY_MS

    /**
     * Whether [millis] falls on the same local calendar day as [now]. Zero or
     * less is "never", which is what the store holds before the driver has
     * ever been home — and a stale day lifts the silence at midnight without
     * anyone having to clear it.
     */
    fun isSameDay(millis: Long, now: Calendar): Boolean {
        if (millis <= 0L) return false
        val then = (now.clone() as Calendar).apply { timeInMillis = millis }
        return then.get(Calendar.YEAR) == now.get(Calendar.YEAR) &&
            then.get(Calendar.DAY_OF_YEAR) == now.get(Calendar.DAY_OF_YEAR)
    }

    /**
     * Whether the home-office afternoon check could change the answer, and so
     * whether the receiver should spend a position fix finding out.
     */
    fun homeCheckApplies(hourOfDay: Int, departedToday: Boolean): Boolean =
        hourOfDay >= HOME_CHECK_FROM_HOUR && !departedToday

    /**
     * Whether a fix at [latitude]/[longitude] is within the home zone centred
     * on [homeLatitude]/[homeLongitude] with [radiusMeters], plus
     * [HOME_GRACE_METERS].
     */
    fun isAtHome(
        latitude: Double,
        longitude: Double,
        homeLatitude: Double,
        homeLongitude: Double,
        radiusMeters: Double,
    ): Boolean =
        distanceMeters(latitude, longitude, homeLatitude, homeLongitude) <=
            radiusMeters + HOME_GRACE_METERS

    /** Haversine, matching the app's own LocationService.haversineDistance. */
    fun distanceMeters(lat1: Double, lon1: Double, lat2: Double, lon2: Double): Double {
        val r = 6_371_000.0
        val dLat = Math.toRadians(lat2 - lat1)
        val dLon = Math.toRadians(lon2 - lon1)
        val a = Math.sin(dLat / 2) * Math.sin(dLat / 2) +
            Math.cos(Math.toRadians(lat1)) * Math.cos(Math.toRadians(lat2)) *
            Math.sin(dLon / 2) * Math.sin(dLon / 2)
        return 2 * r * Math.asin(Math.sqrt(a))
    }

    /** Mon–Fri in the device's local time, which is the driver's own week. */
    fun isWorkday(dayOfWeek: Int): Boolean =
        dayOfWeek != Calendar.SATURDAY && dayOfWeek != Calendar.SUNDAY
}
