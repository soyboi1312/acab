package tech.acab.app.ble

import android.app.Activity
import android.companion.AssociationInfo
import android.companion.AssociationRequest
import android.companion.BluetoothDeviceFilter
import android.companion.CompanionDeviceManager
import android.companion.CompanionDeviceService
import android.companion.DevicePresenceEvent
import android.content.Context
import android.content.IntentSender
import android.content.pm.PackageManager
import android.os.Build
import androidx.annotation.RequiresApi

/**
 * Brings Live Mode back after Android ends the app's process. The Android analog of the iOS
 * central's restore identifier (BLEManager.willRestoreState): the link belongs to this process,
 * so a low-memory kill or an OEM battery manager drops the board, the Live Mode notification and
 * the foreground service together, and START_NOT_STICKY (AcabLinkService) means nothing returns
 * until the user reopens the app.
 *
 * With the board associated through CompanionDeviceManager and its presence observed, Android
 * itself watches for the board and binds [BoardPresenceService] when it shows up, starting the
 * process if it is gone; AcabBleManager.onBoardPresent re-arms the reconnect and Live Mode. An
 * associated app may also start a foreground service from the background
 * (REQUEST_COMPANION_START_FOREGROUND_SERVICES_FROM_BACKGROUND), which a plain wake could not.
 *
 * Presence observing is API 31+, so nothing here runs below it. Observing is on only while the
 * user wants Live Mode on this board: MainActivity turns it on whenever Live Mode runs on a ready
 * link, and AcabBleManager.disconnect turns it off.
 */
internal object BoardPresence {
    private const val PREFS = "acab_ui"
    private const val KEY_DECLINED = "companion_declined_addresses"

    fun supported(context: Context): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            context.packageManager.hasSystemFeature(PackageManager.FEATURE_COMPANION_DEVICE_SETUP)

    private fun cdm(context: Context): CompanionDeviceManager? =
        context.getSystemService(CompanionDeviceManager::class.java)

    @Suppress("DEPRECATION")   // associations: the pre-33 list, kept for 31 and 32
    fun isAssociated(context: Context, address: String): Boolean = runCatching {
        val m = cdm(context) ?: return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            m.myAssociations.any { it.deviceMacAddress?.toString().equals(address, ignoreCase = true) }
        } else {
            m.associations.any { it.equals(address, ignoreCase = true) }
        }
    }.getOrDefault(false)

    /** The user turned the system dialog down for this board: never ask again for it. */
    fun declined(context: Context, address: String): Boolean =
        prefs(context).getStringSet(KEY_DECLINED, emptySet()).orEmpty()
            .any { it.equals(address, ignoreCase = true) }

    fun markDeclined(context: Context, address: String) {
        val set = prefs(context).getStringSet(KEY_DECLINED, emptySet()).orEmpty().toMutableSet()
        set += address.uppercase()
        prefs(context).edit().putStringSet(KEY_DECLINED, set).apply()
    }

    /** Idempotent. Throws inside runCatching when [address] is not associated. */
    @Suppress("DEPRECATION")   // the address overload; its API 36 replacement adds nothing here
    fun observe(context: Context, address: String) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S || !supported(context)) return
        runCatching { cdm(context)?.startObservingDevicePresence(address) }
    }

    @Suppress("DEPRECATION")
    fun stopObserving(context: Context, address: String) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S || !supported(context)) return
        runCatching { cdm(context)?.stopObservingDevicePresence(address) }
    }

    /**
     * Opens Android's one-time "allow Beacons to manage <board>" dialog through [launch]. The board
     * is bonded and connected, and with one connection slot it does not advertise while linked, so
     * the request is a single-device filter on its address: Android offers a bonded, connected
     * match without scanning for it. [failed] runs when the system will not show the dialog.
     */
    @RequiresApi(Build.VERSION_CODES.S)
    fun associate(
        activity: Activity,
        address: String,
        launch: (IntentSender) -> Unit,
        failed: () -> Unit,
    ) {
        val m = cdm(activity) ?: return failed()
        val request = AssociationRequest.Builder()
            .addDeviceFilter(BluetoothDeviceFilter.Builder().setAddress(address).build())
            .setSingleDevice(true)
            .build()
        val outcome = runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                m.associate(request, activity.mainExecutor, object : CompanionDeviceManager.Callback() {
                    override fun onAssociationPending(intentSender: IntentSender) = launch(intentSender)
                    override fun onAssociationCreated(associationInfo: AssociationInfo) = Unit
                    override fun onFailure(error: CharSequence?) = failed()
                })
            } else {
                @Suppress("DEPRECATION")
                m.associate(request, object : CompanionDeviceManager.Callback() {
                    @Suppress("OVERRIDE_DEPRECATION")
                    override fun onDeviceFound(intentSender: IntentSender) = launch(intentSender)
                    override fun onFailure(error: CharSequence?) = failed()
                }, null)
            }
        }
        if (outcome.isFailure) failed()
    }

    private fun prefs(context: Context) = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
}

/**
 * Bound by Android when an associated board whose presence is observed shows up (and while it
 * stays in range or linked), starting the process if Android had ended it. Also called while the
 * app is alive and linked, when the link's own connection counts as "present"; onBoardPresent
 * ignores those.
 */
@RequiresApi(Build.VERSION_CODES.S)
class BoardPresenceService : CompanionDeviceService() {
    @Deprecated("API 33 adds onDeviceAppeared(AssociationInfo); this one still serves API 31-32")
    override fun onDeviceAppeared(address: String) {
        AcabBleManager.getInstance(this).onBoardPresent(address)
    }

    // Abstract on API 31-32: without this override a disappearance there is an AbstractMethodError.
    @Deprecated("API 33 adds onDeviceDisappeared(AssociationInfo)")
    override fun onDeviceDisappeared(address: String) = Unit

    @Deprecated("API 36 adds onDevicePresenceEvent; this one still serves API 33-35")
    @RequiresApi(Build.VERSION_CODES.TIRAMISU)
    override fun onDeviceAppeared(associationInfo: AssociationInfo) {
        associationInfo.deviceMacAddress?.toString()?.let {
            AcabBleManager.getInstance(this).onBoardPresent(it)
        }
    }

    // API 36. Which of the two Android calls for an address-observed board is not pinned down, so
    // both are handled; onBoardPresent ignores the second, which finds the reconnect under way.
    @RequiresApi(Build.VERSION_CODES.BAKLAVA)
    override fun onDevicePresenceEvent(event: DevicePresenceEvent) {
        if (event.event != DevicePresenceEvent.EVENT_BLE_APPEARED &&
            event.event != DevicePresenceEvent.EVENT_BT_CONNECTED) return
        val address = runCatching {
            getSystemService(CompanionDeviceManager::class.java)?.myAssociations
                ?.firstOrNull { it.id == event.associationId }?.deviceMacAddress?.toString()
        }.getOrNull() ?: return
        AcabBleManager.getInstance(this).onBoardPresent(address)
    }
}
