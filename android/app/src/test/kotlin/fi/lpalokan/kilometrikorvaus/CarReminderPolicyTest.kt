package fi.lpalokan.kilometrikorvaus

import java.util.Calendar
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * [CarReminderPolicy] is the whole of the car reminder's judgement, and the
 * receiver around it cannot be exercised at all — an emulator has no
 * Bluetooth to connect, which is why the Gherkin suite stops at the mirror.
 * These run on the JVM, where the policy's deliberate freedom from Android
 * types is what makes them possible.
 */
class CarReminderPolicyTest {

    private val monday = Calendar.MONDAY
    private val saturday = Calendar.SATURDAY
    private val sunday = Calendar.SUNDAY

    @Test
    fun `connecting with no trip open asks the driver to start one`() {
        assertEquals(
            CarReminder.START,
            CarReminderPolicy.reminderFor(
                connected = true,
                tripActive = false,
                dayOfWeek = monday,
            ),
        )
    }

    @Test
    fun `connecting with a trip already open says nothing`() {
        assertNull(
            CarReminderPolicy.reminderFor(
                connected = true,
                tripActive = true,
                dayOfWeek = monday,
            ),
        )
    }

    @Test
    fun `disconnecting with a trip open asks the driver to end it`() {
        assertEquals(
            CarReminder.STOP,
            CarReminderPolicy.reminderFor(
                connected = false,
                tripActive = true,
                dayOfWeek = monday,
            ),
        )
    }

    @Test
    fun `disconnecting with nothing open says nothing`() {
        assertNull(
            CarReminderPolicy.reminderFor(
                connected = false,
                tripActive = false,
                dayOfWeek = monday,
            ),
        )
    }

    @Test
    fun `the weekend is never a tyomatka`() {
        for (day in listOf(saturday, sunday)) {
            assertNull(
                CarReminderPolicy.reminderFor(
                    connected = true,
                    tripActive = false,
                    dayOfWeek = day,
                ),
            )
            assertNull(
                CarReminderPolicy.reminderFor(
                    connected = false,
                    tripActive = true,
                    dayOfWeek = day,
                ),
            )
        }
    }

    // ── The movement gate ──────────────────────────────────────────────────
    //
    // A head unit drops the link for reasons that are not the ignition. Left
    // ungated, every one of those during an open trip was a "Päättyikö ajo?"
    // at road speed — the same false prompt the app's own movement gate
    // exists to prevent, arriving by a route that gate could not see.

    @Test
    fun `a dropout while the car is still moving says nothing`() {
        assertNull(
            CarReminderPolicy.reminderFor(
                connected = false,
                tripActive = true,
                dayOfWeek = monday,
                millisSinceDrivingEvidence = 2_000L,
            ),
        )
    }

    @Test
    fun `a disconnect after the car has stopped still asks`() {
        assertEquals(
            CarReminder.STOP,
            CarReminderPolicy.reminderFor(
                connected = false,
                tripActive = true,
                dayOfWeek = monday,
                millisSinceDrivingEvidence =
                    CarReminderPolicy.MOVING_RECENCY_MS + 1_000L,
            ),
        )
    }

    @Test
    fun `no movement evidence at all prompts as before`() {
        // GPS unavailable, permission denied, or no fix yet this trip. A
        // missing signal must not cost the driver the prompt — the reminder
        // is the only thing standing between them and an unlogged trip.
        assertEquals(
            CarReminder.STOP,
            CarReminderPolicy.reminderFor(
                connected = false,
                tripActive = true,
                dayOfWeek = monday,
                millisSinceDrivingEvidence = null,
            ),
        )
    }

    @Test
    fun `evidence from the future is not evidence of movement`() {
        // The clock moved, not the car. Prompting is the safe read.
        assertEquals(
            CarReminder.STOP,
            CarReminderPolicy.reminderFor(
                connected = false,
                tripActive = true,
                dayOfWeek = monday,
                millisSinceDrivingEvidence = -5_000L,
            ),
        )
    }

    @Test
    fun `the movement gate never silences the start prompt`() {
        // Connecting is the ignition coming on; whatever the last drive's
        // GPS said has no bearing on it.
        assertEquals(
            CarReminder.START,
            CarReminderPolicy.reminderFor(
                connected = true,
                tripActive = false,
                dayOfWeek = monday,
                millisSinceDrivingEvidence = 1_000L,
            ),
        )
    }

    // ── Home for the day ───────────────────────────────────────────────────
    //
    // The last leg home closes the work day. Every drive after it is free
    // time, and "Aloititko ajon?" on each one is the nagging that gets the
    // reminder swiped away on the morning it matters.

    @Test
    fun `connecting after arriving home today says nothing`() {
        assertNull(
            CarReminderPolicy.reminderFor(
                connected = true,
                tripActive = false,
                dayOfWeek = monday,
                arrivedHomeToday = true,
            ),
        )
    }

    @Test
    fun `a trip started after arriving home still gets its stop prompt`() {
        // The driver was called back out and logged it. Home earlier today
        // says nothing about whether this trip has ended.
        assertEquals(
            CarReminder.STOP,
            CarReminderPolicy.reminderFor(
                connected = false,
                tripActive = true,
                dayOfWeek = monday,
                arrivedHomeToday = true,
            ),
        )
    }

    @Test
    fun `a home arrival on an earlier day does not silence today`() {
        val now = calendar(2026, Calendar.SEPTEMBER, 29, 7, 30)
        val yesterday = calendar(2026, Calendar.SEPTEMBER, 28, 17, 0)
        assertEquals(
            false,
            CarReminderPolicy.isSameDay(yesterday.timeInMillis, now),
        )
    }

    @Test
    fun `a home arrival earlier the same day counts`() {
        val now = calendar(2026, Calendar.SEPTEMBER, 29, 19, 0)
        val home = calendar(2026, Calendar.SEPTEMBER, 29, 16, 45)
        assertEquals(true, CarReminderPolicy.isSameDay(home.timeInMillis, now))
    }

    @Test
    fun `no home arrival at all is not today`() {
        val now = calendar(2026, Calendar.SEPTEMBER, 29, 19, 0)
        assertEquals(false, CarReminderPolicy.isSameDay(0L, now))
    }

    private fun calendar(year: Int, month: Int, day: Int, hour: Int, minute: Int) =
        Calendar.getInstance().apply {
            clear()
            set(year, month, day, hour, minute)
        }

    // "Ei tänään" on the start prompt: a home-office day or a day off, when
    // the driver knows in the morning that nothing today is a work drive.

    @Test
    fun `not today silences the start prompt for the rest of the day`() {
        assertNull(
            CarReminderPolicy.reminderFor(
                connected = true,
                tripActive = false,
                dayOfWeek = monday,
                dismissedToday = true,
            ),
        )
    }

    @Test
    fun `not today leaves the stop prompt alone`() {
        assertEquals(
            CarReminder.STOP,
            CarReminderPolicy.reminderFor(
                connected = false,
                tripActive = true,
                dayOfWeek = monday,
                dismissedToday = true,
            ),
        )
    }

    // After 14:00, with no trip logged today and the phone at home, the drive
    // is an errand on a home-office day, not the commute.

    @Test
    fun `an afternoon at home with no trip today says nothing`() {
        assertNull(
            CarReminderPolicy.reminderFor(
                connected = true,
                tripActive = false,
                dayOfWeek = monday,
                hourOfDay = 14,
                departedToday = false,
                atHome = true,
            ),
        )
    }

    @Test
    fun `a morning at home still prompts`() {
        assertEquals(
            CarReminder.START,
            CarReminderPolicy.reminderFor(
                connected = true,
                tripActive = false,
                dayOfWeek = monday,
                hourOfDay = 13,
                departedToday = false,
                atHome = true,
            ),
        )
    }

    @Test
    fun `an afternoon at home after a trip today still prompts`() {
        assertEquals(
            CarReminder.START,
            CarReminderPolicy.reminderFor(
                connected = true,
                tripActive = false,
                dayOfWeek = monday,
                hourOfDay = 15,
                departedToday = true,
                atHome = true,
            ),
        )
    }

    @Test
    fun `an afternoon away from home still prompts`() {
        assertEquals(
            CarReminder.START,
            CarReminderPolicy.reminderFor(
                connected = true,
                tripActive = false,
                dayOfWeek = monday,
                hourOfDay = 15,
                departedToday = false,
                atHome = false,
            ),
        )
    }

    @Test
    fun `an afternoon with no position still prompts`() {
        assertEquals(
            CarReminder.START,
            CarReminderPolicy.reminderFor(
                connected = true,
                tripActive = false,
                dayOfWeek = monday,
                hourOfDay = 15,
                departedToday = false,
                atHome = null,
            ),
        )
    }

    @Test
    fun `the home check is only worth a fix in the afternoon before any trip`() {
        assertTrue(CarReminderPolicy.homeCheckApplies(14, departedToday = false))
        assertFalse(CarReminderPolicy.homeCheckApplies(13, departedToday = false))
        assertFalse(CarReminderPolicy.homeCheckApplies(16, departedToday = true))
    }

    @Test
    fun `a fix inside the home radius plus grace is at home`() {
        // About 300 m north of the centre: outside a 200 m zone, inside its
        // grace.
        assertTrue(
            CarReminderPolicy.isAtHome(60.1727, 24.94, 60.17, 24.94, 200.0),
        )
    }

    @Test
    fun `a fix a kilometre away is not at home`() {
        assertFalse(
            CarReminderPolicy.isAtHome(60.179, 24.94, 60.17, 24.94, 200.0),
        )
    }
}
