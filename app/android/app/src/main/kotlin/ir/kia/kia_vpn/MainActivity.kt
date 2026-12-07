package ir.kia.kia_vpn

import android.app.Activity
import android.content.Intent
import android.net.VpnService
import android.content.pm.PackageManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var permissionResult: MethodChannel.Result? = null
    private var pendingStart: (() -> Unit)? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "kia/vpn/events").setStreamHandler(VpnEvents)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "kia/vpn").setMethodCallHandler { call, result ->
            when (call.method) {
                "connect" -> {
                    val req = try { VpnRequest.fromMap(call.arguments as Map<*, *>) } catch (e: Exception) { result.error("bad_args", e.message, null); return@setMethodCallHandler }
                    val boot = getSharedPreferences("kia_boot", MODE_PRIVATE).edit()
                    if ((call.arguments as Map<*, *>)["autoStart"] == true) boot.putString("request", req.toJson()) else boot.remove("request")
                    boot.apply()
                    askVpnPermission(result) { OpenVpnBridge.stop(this, quiet = true); startVpn(req) }
                }
                "connectOpenVpn" -> {
                    val a = call.arguments as Map<*, *>
                    val cfg = a["config"] as? String
                    if (cfg == null) { result.error("bad_args", "config missing", null); return@setMethodCallHandler }
                    val mode = (a["mode"] as? String) ?: "all"
                    val apps = (a["apps"] as? List<*>)?.map { it.toString() } ?: emptyList()
                    val user = a["user"] as? String
                    val pass = a["pass"] as? String
                    val kill = a["killSwitch"] == true
                    val leak = a["dnsLeak"] != false
                    askVpnPermission(result) {
                        startService(Intent(this, KiaVpnService::class.java).setAction(KiaVpnService.ACTION_STOP))
                        try { OpenVpnBridge.start(this, cfg, mode, apps, user, pass, kill, leak) }
                        catch (e: Exception) { VpnEvents.status("failed", e.message) }
                    }
                }
                "disconnect" -> {
                    OpenVpnBridge.stop(this)
                    startService(Intent(this, KiaVpnService::class.java).setAction(KiaVpnService.ACTION_STOP))
                    result.success(true)
                }
                "autoStartOff" -> { getSharedPreferences("kia_boot", MODE_PRIVATE).edit().remove("request").apply(); result.success(true) }
                "readLog" -> result.success(runCatching { java.io.File(filesDir, "singbox.log").readText().takeLast(6000) }.getOrDefault(""))
                "nativeLibDir" -> result.success(applicationInfo.nativeLibraryDir)
                "sdkInt" -> result.success(android.os.Build.VERSION.SDK_INT)
                "openVpnSettings" -> { startActivity(Intent(android.provider.Settings.ACTION_VPN_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)); result.success(true) }
                "apps" -> result.success(installedApps())
                else -> result.notImplemented()
            }
        }
    }

    /** Asks for the system VPN permission when needed, then runs [go]. */
    private fun askVpnPermission(result: MethodChannel.Result, go: () -> Unit) {
        val prep = VpnService.prepare(this)
        if (prep == null) { go(); result.success(true) }
        else { pendingStart = go; permissionResult = result; startActivityForResult(prep, 7001) }
    }

    private fun startVpn(req: VpnRequest) {
        KiaVpnService.pending = req
        val i = Intent(this, KiaVpnService::class.java).setAction(KiaVpnService.ACTION_START)
        if (android.os.Build.VERSION.SDK_INT >= 26) startForegroundService(i) else startService(i)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == 7001) {
            val r = permissionResult; val go = pendingStart
            permissionResult = null; pendingStart = null
            if (resultCode == Activity.RESULT_OK && go != null) { go(); r?.success(true) }
            else r?.error("denied", "اجازه‌ی VPN داده نشد", null)
            return
        }
        @Suppress("DEPRECATION") super.onActivityResult(requestCode, resultCode, data)
    }

    private fun installedApps(): List<Map<String, String>> {
        val pm = packageManager
        val launch = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        return pm.queryIntentActivities(launch, 0)
            .map { it.activityInfo.packageName to it.loadLabel(pm).toString() }
            .filter { it.first != packageName }
            .distinctBy { it.first }
            .map { mapOf("id" to it.first, "label" to it.second) }
    }
}
