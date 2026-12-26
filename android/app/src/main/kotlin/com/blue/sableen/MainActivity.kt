package com.blue.sableen

import io.flutter.embedding.android.FlutterActivity
import android.app.AppOpsManager
import android.app.PictureInPictureParams
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ActivityInfo
import android.content.res.Configuration
import android.os.Build
import android.net.Uri
import android.provider.Settings
import android.util.Rational
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import kotlin.math.abs
import kotlin.math.round

class MainActivity : FlutterActivity() {
    private var requested = 0.0
    private var resumed = false
    private var display: MethodChannel? = null
    private var nfcHandoff: NfcHandoffChannel? = null
    private var updates: UpdateChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        updates = UpdateChannel(this, messenger)
        nfcHandoff = NfcHandoffChannel(this, messenger) {
            resumed && (Build.VERSION.SDK_INT < 24 || !isInPictureInPictureMode)
        }
        display = MethodChannel(messenger, "sableen/display")
        display?.setMethodCallHandler { call, result ->
            if (call.method == "cadence") {
                requested = (call.arguments as? Number)?.toDouble() ?: 0.0
                if (resumed) applyCadence(requested)
                result.success(null)
            } else when (call.method) {
                "supportsPip" -> result.success(supportsPip())
                "isPipAllowed" -> result.success(isPipAllowed())
                "openAppSettings" -> result.success(openAccessSettings(pictureInPicture = call.arguments == true))
                "setPlaybackOrientation" -> {
                    result.success(setPlaybackOrientation(landscape = call.arguments == "landscape"))
                }
                "isPip" -> result.success(Build.VERSION.SDK_INT >= 24 && isInPictureInPictureMode)
                "enterPip" -> {
                    val aspect = (call.arguments as? Number)?.toDouble() ?: 1.0
                    val ratio = Rational((aspect.coerceIn(0.42, 2.38) * 1000).toInt(), 1000)
                    val entered = if (Build.VERSION.SDK_INT >= 26 && isPipAllowed() && resumed) {
                        try { enterPictureInPictureMode(PictureInPictureParams.Builder().setAspectRatio(ratio).build()) }
                        catch (_: IllegalStateException) { false }
                        catch (_: SecurityException) { false }
                    } else false
                    result.success(entered)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun supportsPip() = Build.VERSION.SDK_INT >= 26 &&
        packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)

    @Suppress("DEPRECATION")
    private fun isPipAllowed(): Boolean {
        if (!supportsPip()) return false
        val ops = getSystemService(AppOpsManager::class.java) ?: return false
        val uid = applicationInfo.uid
        val operation = AppOpsManager.OPSTR_PICTURE_IN_PICTURE
        val mode = if (Build.VERSION.SDK_INT >= 29) {
            ops.unsafeCheckOpNoThrow(operation, uid, packageName)
        } else {
            ops.checkOpNoThrow(operation, uid, packageName)
        }
        return mode != AppOpsManager.MODE_IGNORED && mode != AppOpsManager.MODE_ERRORED
    }

    private fun openAccessSettings(pictureInPicture: Boolean): Boolean {
        val appUri = Uri.fromParts("package", packageName, null)
        val actions = if (pictureInPicture) {
            listOf("android.settings.PICTURE_IN_PICTURE_SETTINGS", Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
        } else {
            listOf(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
        }
        for (action in actions) {
            try {
                startActivity(Intent(action, appUri))
                return true
            } catch (_: ActivityNotFoundException) {
                // Some devices expose special app access from app details only.
            } catch (_: SecurityException) {
                // Device policy can restrict opening Settings activities.
            }
        }
        return false
    }

    private fun setPlaybackOrientation(landscape: Boolean): Boolean {
        if (landscape && (isInMultiWindowMode || isInPictureInPictureMode ||
                Settings.System.getInt(contentResolver, Settings.System.ACCELEROMETER_ROTATION, 0) == 0)) {
            return false
        }
        requestedOrientation = if (landscape) {
            ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
        } else {
            ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
        }
        return true
    }

    override fun onPictureInPictureModeChanged(inPip: Boolean, newConfig: Configuration) {
        super.onPictureInPictureModeChanged(inPip, newConfig)
        if (inPip) nfcHandoff?.stop()
        display?.invokeMethod("pipChanged", inPip)
    }

    @Suppress("DEPRECATION")
    private fun applyCadence(fps: Double) {
        if (Build.VERSION.SDK_INT < 31) return
        val screen = windowManager.defaultDisplay
        val active = screen.mode
        val params = window.attributes
        fun matches(rate: Float): Boolean {
            val multiple = round(rate / fps)
            return rate >= 59.5f && multiple >= 1 && abs(rate - multiple * fps) <= 0.5
        }
        // The Flutter window also presents controls. Keep the current refresh
        // rate when it matches, and only request a seamless alternative.
        val target = when {
            !fps.isFinite() || fps !in 1.0..240.0 -> 0
            matches(active.refreshRate) -> params.preferredDisplayModeId.takeIf { it == active.modeId } ?: 0
            else -> screen.supportedModes.asSequence()
                .filter { it.physicalWidth == active.physicalWidth && it.physicalHeight == active.physicalHeight }
                .filter { mode ->
                    matches(mode.refreshRate) && active.alternativeRefreshRates.any {
                        abs(it - mode.refreshRate) <= 0.1f
                    }
                }
                .minByOrNull { abs(it.refreshRate - active.refreshRate) }?.modeId ?: 0
        }
        if (params.preferredDisplayModeId != target) {
            params.preferredDisplayModeId = target
            window.attributes = params
        }
    }

    override fun onPause() {
        resumed = false
        applyCadence(0.0)
        nfcHandoff?.stop()
        super.onPause()
    }

    override fun onResume() {
        super.onResume()
        resumed = true
        applyCadence(requested)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        updates?.close()
        updates = null
        nfcHandoff?.close()
        nfcHandoff = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
