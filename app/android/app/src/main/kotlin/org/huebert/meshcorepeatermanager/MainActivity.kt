package org.huebert.meshcorepeatermanager

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.WifiNetworkSpecifier
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.WindowManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
  private var wifiCallback: ConnectivityManager.NetworkCallback? = null
  private var pendingHotspot: Pair<String, MethodChannel.Result>? = null
  private val permissionRequestCode = 4123

  private companion object {
    const val wifiLogTag = "MeshCoreWifi"
  }

  override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
    super.configureFlutterEngine(flutterEngine)
    MethodChannel(
      flutterEngine.dartExecutor.binaryMessenger,
      "org.huebert.meshcorepeatermanager/screen"
    ).setMethodCallHandler { call, result ->
      if (call.method == "setScreenOn") {
        val enabled = call.argument<Boolean>("enabled") == true
        if (enabled) {
          window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        } else {
          window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
        result.success(null)
      } else {
        result.notImplemented()
      }
    }
    MethodChannel(
      flutterEngine.dartExecutor.binaryMessenger,
      "org.huebert.meshcorepeatermanager/wifi"
    ).setMethodCallHandler { call, result ->
      if (call.method == "join") {
        val ssid = call.argument<String>("ssid") ?: ""
        joinHotspot(ssid, result)
      } else if (call.method == "leave") {
        leaveHotspot()
        result.success(null)
      } else {
        result.notImplemented()
      }
    }
  }

  private fun joinHotspot(ssid: String, result: MethodChannel.Result) {
    if (ssid.isEmpty() || Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
      result.success("unavailable")
      return
    }
    // The join needs the nearby-devices permission. Keep this call pending
    // across the system prompt and continue into the network dialog once it is
    // granted, so a first attempt does not fail with a misleading refusal.
    if (!hasWifiPermission()) {
      Log.i(wifiLogTag, "requesting nearby-devices permission")
      pendingHotspot = ssid to result
      ActivityCompat.requestPermissions(
        this, arrayOf(wifiPermission()), permissionRequestCode
      )
      return
    }
    try {
      val specifier = WifiNetworkSpecifier.Builder().setSsid(ssid).build()
      val request = NetworkRequest.Builder()
        .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
        .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
        .setNetworkSpecifier(specifier)
        .build()
      val connectivity =
        getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
      // Drop any prior request so a stale network cannot shadow the new one.
      // A finished request can already be unregistered by the system; that is
      // not a reason to fail this fresh join.
      wifiCallback?.let {
        try {
          connectivity.unregisterNetworkCallback(it)
        } catch (_: IllegalArgumentException) {
          // Already gone.
        }
      }
      wifiCallback = null
      val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
          connectivity.bindProcessToNetwork(network)
          Handler(Looper.getMainLooper()).post {
            result.success("joined")
          }
        }

        override fun onUnavailable() {
          wifiCallback = null
          Log.w(wifiLogTag, "hotspot request unavailable")
          Handler(Looper.getMainLooper()).post {
            result.success("unavailable")
          }
        }
      }
      wifiCallback = callback
      connectivity.requestNetwork(request, callback, 30000)
    } catch (e: SecurityException) {
      Log.e(wifiLogTag, "hotspot join security failure", e)
      result.success("denied")
    } catch (e: IllegalArgumentException) {
      Log.e(wifiLogTag, "hotspot join request rejected", e)
      result.success("unavailable")
    } catch (e: IllegalStateException) {
      Log.e(wifiLogTag, "hotspot join state failure", e)
      result.success("unavailable")
    }
  }

  private fun leaveHotspot() {
    val connectivity =
      getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
    try {
      wifiCallback?.let { connectivity.unregisterNetworkCallback(it) }
    } catch (_: IllegalArgumentException) {
      // Already gone.
    }
    wifiCallback = null
    connectivity.bindProcessToNetwork(null)
  }

  private fun wifiPermission(): String {
    return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
      Manifest.permission.NEARBY_WIFI_DEVICES
    } else {
      Manifest.permission.ACCESS_FINE_LOCATION
    }
  }

  private fun hasWifiPermission(): Boolean {
    return ContextCompat.checkSelfPermission(this, wifiPermission()) ==
      PackageManager.PERMISSION_GRANTED
  }

  override fun onRequestPermissionsResult(
    requestCode: Int, permissions: Array<out String>, grantResults: IntArray
  ) {
    super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    if (requestCode != permissionRequestCode) return
    val pending = pendingHotspot ?: return
    pendingHotspot = null
    if (grantResults.isNotEmpty() &&
      grantResults[0] == PackageManager.PERMISSION_GRANTED
    ) {
      Log.i(wifiLogTag, "nearby-devices permission granted")
      joinHotspot(pending.first, pending.second)
    } else {
      Log.w(wifiLogTag, "nearby-devices permission denied")
      pending.second.success("denied")
    }
  }
}
