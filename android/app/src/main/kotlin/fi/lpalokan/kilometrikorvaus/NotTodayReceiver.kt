package fi.lpalokan.kilometrikorvaus

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import androidx.core.app.NotificationManagerCompat

/**
 * "Ei tänään" on the car's start prompt: a home-office day, a day off, a
 * PTO — the driver knows no drive today is a work trip, so
 * [CarReminderPolicy] keeps "Aloititko ajon?" quiet until midnight.
 *
 * A receiver of its own rather than an extra action on [CarBluetoothReceiver]
 * so it can stay unexported: only the notification's PendingIntent can reach
 * it. Starting a trip in the app lifts the silence again (see MainActivity's
 * setTripActive), since that means the plan changed.
 */
class NotTodayReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        BluetoothTriggerStore.setStartDismissedAt(context, System.currentTimeMillis())
        NotificationManagerCompat.from(context)
            .cancel(CarBluetoothReceiver.CONNECTED_NOTIFICATION_ID)
    }
}
