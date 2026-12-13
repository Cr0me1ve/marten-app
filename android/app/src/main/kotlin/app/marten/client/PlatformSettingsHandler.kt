package app.marten.client

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.graphics.Bitmap
import android.graphics.Canvas
import android.net.Uri
import android.os.Build
import com.google.gson.Gson
import com.google.gson.annotations.SerializedName
import app.marten.client.Application.Companion.packageManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import io.flutter.plugin.common.StandardMethodCodec
import java.io.ByteArrayOutputStream


class PlatformSettingsHandler : FlutterPlugin, MethodChannel.MethodCallHandler, ActivityAware,
    PluginRegistry.ActivityResultListener {
    private var channel: MethodChannel? = null
    private var activity: Activity? = null
    private lateinit var ignoreRequestResult: MethodChannel.Result

    companion object {
        const val channelName = "app.marten.client/platform"

        const val REQUEST_IGNORE_BATTERY_OPTIMIZATIONS = 44
        val gson = Gson()

        enum class Trigger(val method: String) {
            IsIgnoringBatteryOptimizations("is_ignoring_battery_optimizations"),
            RequestIgnoreBatteryOptimizations("request_ignore_battery_optimizations"),
            GetInstalledPackages("get_installed_packages"),
            GetPackagesIcon("get_package_icon"),
        }
    }

    override fun onAttachedToEngine(flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        val taskQueue = flutterPluginBinding.binaryMessenger.makeBackgroundTaskQueue()
        channel = MethodChannel(
            flutterPluginBinding.binaryMessenger,
            channelName,
            StandardMethodCodec.INSTANCE,
            taskQueue
        )
        channel!!.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        activity = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activity = binding.activity
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivity() {
        activity = null
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode == REQUEST_IGNORE_BATTERY_OPTIMIZATIONS) {
            ignoreRequestResult.success(resultCode == Activity.RESULT_OK)
            return true
        }
        return false
    }

    data class AppItem(
        @SerializedName("package-name") val packageName: String,
        @SerializedName("name") val name: String,
        @SerializedName("is-system-app") val isSystemApp: Boolean,
        @SerializedName("has-launcher") val hasLauncher: Boolean,
    )

    @SuppressLint("BatteryLife")
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "get_crash_diagnostics" -> {
                result.success(app.marten.client.crashreporting.EarlyCrashReports.snapshot(Application.application))
            }
            "set_crash_reporting_phase" -> {
                app.marten.client.crashreporting.EarlyCrashReports.notePhase(Application.application, call.arguments as? String ?: "unknown")
                result.success(null)
            }
            "discard_early_crash_reports" -> {
                app.marten.client.crashreporting.EarlyCrashReports.clear(Application.application)
                result.success(null)
            }
            "get_local_crash_directory" -> {
                result.success(java.io.File(app.marten.client.crashreporting.EarlyCrashReports.directory(Application.application), "flutter").path)
            }
            "is_crash_reporting_admitted" -> {
                result.success(app.marten.client.crashreporting.NativeCrashDiagnostics.isNetworkAdmissionAllowed() &&
                    app.marten.client.bg.BoxService.hasVerifiedRouteForOptionalBackgroundWork())
            }
            "read_early_crash_reports" -> {
                result.success(app.marten.client.crashreporting.EarlyCrashReports.read(Application.application))
            }
            "acknowledge_early_crash_reports" -> {
                app.marten.client.crashreporting.EarlyCrashReports.acknowledge(Application.application,
                    (call.arguments as? List<*>)?.filterIsInstance<String>().orEmpty())
                result.success(null)
            }
            "mark_crash_reporting_ready" -> {
                app.marten.client.crashreporting.EarlyCrashReports.markSdkReady(Application.application)
                result.success(null)
            }
            "set_core_crash_reporting" -> {
                app.marten.client.crashreporting.EarlyCrashReports.setCollectionEnabled(Application.application, call.arguments == true)
                app.marten.client.bg.RemoteMobile.updateCrashReporting(call.arguments as? Boolean ?: false)
                result.success(null)
            }
            Trigger.IsIgnoringBatteryOptimizations.method -> {
                result.runCatching {
                    success(
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            Application.powerManager.isIgnoringBatteryOptimizations(Application.application.packageName)
                        } else {
                            true
                        }
                    )
                }
            }

            Trigger.RequestIgnoreBatteryOptimizations.method -> {
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
                    return result.success(true)
                }
                val intent = Intent(
                    android.provider.Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                    Uri.parse("package:${Application.application.packageName}")
                )
                ignoreRequestResult = result
                activity?.startActivityForResult(intent, REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
            }

            Trigger.GetInstalledPackages.method -> {
                // This channel already runs on a background task queue.
                runCatching { installedAppCatalog() }.fold(result::success) {
                    result.error("installed_apps", "Could not read installed applications", null)
                }
            }

            Trigger.GetPackagesIcon.method -> {
                val packageName = call.argument<String>("packageName")
                val icon = packageName?.let { runCatching { appIcon(it) }.getOrNull() }
                result.success(icon)
            }

            else -> result.notImplemented()
        }
    }

    @Suppress("DEPRECATION")
    private fun installedAppCatalog(): String {
        val ownPackage = Application.application.packageName
        val launcherIntent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        val launchablePackages = packageManager.queryIntentActivities(launcherIntent, 0)
            .mapTo(HashSet()) { it.activityInfo.packageName }
        val installed = packageManager.getInstalledApplications(0)
            .mapNotNull { app ->
                if (app.packageName == ownPackage) return@mapNotNull null
                AppItem(
                    app.packageName,
                    app.loadLabel(packageManager).toString(),
                    app.flags and (ApplicationInfo.FLAG_SYSTEM or ApplicationInfo.FLAG_UPDATED_SYSTEM_APP) != 0,
                    app.packageName in launchablePackages,
                )
            }
            .sortedWith(compareBy(String.CASE_INSENSITIVE_ORDER) { app: AppItem -> app.name }.thenBy { it.packageName })
        return gson.toJson(installed)
    }

    private fun appIcon(packageName: String): ByteArray? {
        val drawable = packageManager.getApplicationIcon(packageName)
        val size = 96
        val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        try {
            drawable.setBounds(0, 0, size, size)
            drawable.draw(Canvas(bitmap))
            val output = ByteArrayOutputStream()
            return if (bitmap.compress(Bitmap.CompressFormat.PNG, 100, output)) output.toByteArray() else null
        } finally {
            bitmap.recycle()
        }
    }
}
