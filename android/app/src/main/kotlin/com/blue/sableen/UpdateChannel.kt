package com.blue.sableen

import android.app.Activity
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

/** Only hand the system installer an upgrade signed by the current publisher. */
class UpdateChannel(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "sableen/updates")
    private val worker = Executors.newSingleThreadExecutor()

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method != "install") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val path = call.argument<String>("path")
            val version = call.argument<Int>("versionCode")
            if (path == null || version == null) {
                result.error("invalid", "Missing package information", null)
                return@setMethodCallHandler
            }
            worker.execute {
                val apk = runCatching { verifiedPackage(path, version) }.getOrNull()
                activity.runOnUiThread {
                    if (worker.isShutdown || activity.isFinishing || activity.isDestroyed) {
                        result.error("unavailable", "Activity closed", null)
                    } else if (apk == null) {
                        result.error("signature", "Incompatible package or signing certificate", null)
                    } else {
                        openInstaller(apk, result)
                    }
                }
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun verifiedPackage(path: String, expected: Int): File? {
        val apk = File(path).canonicalFile
        val folder = apk.parentFile ?: return null
        if (!apk.isFile || apk.name != "Sableen-android-universal.apk" ||
            !folder.name.startsWith("release-") ||
            folder.parentFile != File(activity.cacheDir, "updates").canonicalFile) return null
        val pm = activity.packageManager
        val flags = if (Build.VERSION.SDK_INT >= 28) PackageManager.GET_SIGNING_CERTIFICATES
                    else PackageManager.GET_SIGNATURES
        val current = pm.getPackageInfo(activity.packageName, flags)
        val next = pm.getPackageArchiveInfo(apk.path, flags) ?: return null
        fun code(info: PackageInfo) = if (Build.VERSION.SDK_INT >= 28) info.longVersionCode
                                      else info.versionCode.toLong()
        fun signers(info: PackageInfo) = if (Build.VERSION.SDK_INT >= 28) {
            info.signingInfo?.apkContentsSigners?.toSet()
        } else info.signatures?.toSet()
        val trusted = signers(current)
        return apk.takeIf {
            next.packageName == activity.packageName && code(next) == expected.toLong() &&
                code(next) > code(current) && !trusted.isNullOrEmpty() && trusted == signers(next)
        }
    }

    private fun openInstaller(apk: File, result: MethodChannel.Result) {
        try {
            if (Build.VERSION.SDK_INT >= 26 && !activity.packageManager.canRequestPackageInstalls()) {
                activity.startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.fromParts("package", activity.packageName, null)))
                result.error("permission", "Confirm install permission and retry", null)
                return
            }
            val uri = FileProvider.getUriForFile(activity, "${activity.packageName}.updates", apk)
            activity.startActivity(Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            })
            result.success(null)
        } catch (_: RuntimeException) {
            result.error("installer", "System installer unavailable", null)
        }
    }

    fun close() {
        channel.setMethodCallHandler(null)
        worker.shutdownNow()
    }
}
