package me.itousouta.itou_md

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.OpenableColumns
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val channelName = "itou_md/install"
    private val localFileChannelName = "itou_md/local_file"
    private val openFileChannelName = "itou_md/open_file"

    private var openFileChannel: MethodChannel? = null
    // The file this activity was launched with ("Open with"), held until
    // Dart asks for it so a cold start doesn't lose it.
    private var pendingOpenFile: Map<String, Any?>? = null

    /// Reads the document an ACTION_VIEW intent points at (uri, display
    /// name and bytes), or null when the intent isn't an openable file.
    private fun readViewIntent(intent: Intent?): Map<String, Any?>? {
        if (intent?.action != Intent.ACTION_VIEW) return null
        val uri = intent.data ?: return null
        return try {
            val bytes = contentResolver.openInputStream(uri)?.use { it.readBytes() }
                ?: return null
            var name: String? = null
            if (uri.scheme == "content") {
                contentResolver.query(
                    uri,
                    arrayOf(OpenableColumns.DISPLAY_NAME),
                    null,
                    null,
                    null
                )?.use { cursor ->
                    if (cursor.moveToFirst()) name = cursor.getString(0)
                }
            }
            mapOf(
                "uri" to uri.toString(),
                "name" to (name ?: uri.lastPathSegment ?: "未命名.md"),
                "bytes" to bytes
            )
        } catch (e: Exception) {
            null
        }
    }

    // singleTop: opening another file while the app is running arrives here
    // instead of creating a new activity.
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val file = readViewIntent(intent) ?: return
        openFileChannel?.invokeMethod("openFile", file)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        pendingOpenFile = readViewIntent(intent)
        openFileChannel =
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, openFileChannelName)
        openFileChannel!!.setMethodCallHandler { call, result ->
            when (call.method) {
                "getInitialFile" -> {
                    result.success(pendingOpenFile)
                    pendingOpenFile = null
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    // Whether this app is allowed to install unknown apps (the
                    // pre-check for launching the system installer on Android
                    // 8+; missing permission makes the install screen silently
                    // never appear).
                    "canRequestPackageInstalls" ->
                        result.success(packageManager.canRequestPackageInstalls())
                    // Opens the system "allow installing unknown apps" screen
                    // for this app.
                    "openUnknownAppSourcesSettings" -> {
                        openUnknownAppSourcesSettings()
                        result.success(null)
                    }
                    // The device's supported ABIs, most-preferred first (e.g.
                    // ["arm64-v8a", "armeabi-v7a"]) — releases ship one APK
                    // per ABI to avoid every install carrying every other
                    // architecture's native code, so the updater needs this
                    // to pick the matching asset.
                    "supportedAbis" ->
                        result.success(Build.SUPPORTED_ABIS.toList())
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, localFileChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    // Writes bytes back to a file picked via ACTION_OPEN_DOCUMENT.
                    // The picker's Uri grant covers read+write for this session, so
                    // opening an output stream on the original content:// Uri lets
                    // us save edits in place instead of forcing a save-as copy.
                    "writeToUri" -> {
                        val uri = call.argument<String>("uri")
                        val bytes = call.argument<ByteArray>("bytes")
                        if (uri == null || bytes == null) {
                            result.error("bad_args", "uri or bytes missing", null)
                            return@setMethodCallHandler
                        }
                        try {
                            val stream = contentResolver.openOutputStream(
                                Uri.parse(uri),
                                "wt"
                            )
                            if (stream == null) {
                                result.error(
                                    "no_stream",
                                    "cannot open output stream for uri",
                                    null
                                )
                                return@setMethodCallHandler
                            }
                            stream.use { it.write(bytes) }
                            result.success(null)
                        } catch (e: Exception) {
                            result.error("write_failed", e.message, null)
                        }
                    }
                    // ACTION_OPEN_DOCUMENT results carry a persistable grant; taking
                    // it keeps the uri writable after the app process dies, so the
                    // identifier saved in recent docs can still be written back to.
                    "persistUriPermission" -> {
                        val uri = call.argument<String>("uri")
                        if (uri == null) {
                            result.error("bad_args", "uri missing", null)
                            return@setMethodCallHandler
                        }
                        try {
                            contentResolver.takePersistableUriPermission(
                                Uri.parse(uri),
                                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                            )
                            result.success(null)
                        } catch (e: Exception) {
                            // Some providers don't grant persistable permission;
                            // the session grant is still valid for now.
                            result.success(false)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun openUnknownAppSourcesSettings() {
        try {
            val intent = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:$packageName")
            )
            startActivity(intent)
        } catch (_: Exception) {
            // Fall back to the generic app details page if the dedicated
            // screen is unavailable on this device.
            startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS))
        }
    }
}
