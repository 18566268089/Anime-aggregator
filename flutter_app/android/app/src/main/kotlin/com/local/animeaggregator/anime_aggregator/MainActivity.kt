package com.local.animeaggregator.anime_aggregator

import android.content.ContentValues
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.provider.Settings
import android.view.WindowManager
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream

class MainActivity : FlutterFragmentActivity() {
    private val channelName = "anime_aggregator/privacy"
    private val reqPixivLogin = 9301
    private var pendingPixivResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setSecureFlag" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        runOnUiThread {
                            if (enabled) {
                                window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                            } else {
                                window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                            }
                        }
                        result.success(enabled)
                    }
                    "getUpdatesDir" -> {
                        val dir = File(cacheDir, "updates")
                        if (!dir.exists()) dir.mkdirs()
                        result.success(dir.absolutePath)
                    }
                    "installApk" -> {
                        val path = call.argument<String>("path")
                        if (path.isNullOrBlank()) {
                            result.error("INVALID_PATH", "APK path is empty", null)
                            return@setMethodCallHandler
                        }
                        try {
                            val file = File(path)
                            if (!file.exists()) {
                                result.error("NOT_FOUND", "APK file not found: $path", null)
                                return@setMethodCallHandler
                            }
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                                !packageManager.canRequestPackageInstalls()
                            ) {
                                val permIntent = Intent(
                                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                    Uri.parse("package:$packageName")
                                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                startActivity(permIntent)
                                result.success("PERMISSION_REQUIRED")
                                return@setMethodCallHandler
                            }
                            val apkUri = FileProvider.getUriForFile(
                                this,
                                "$packageName.fileprovider",
                                file
                            )
                            val installIntent = Intent(Intent.ACTION_VIEW).apply {
                                setDataAndType(apkUri, "application/vnd.android.package-archive")
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            startActivity(installIntent)
                            result.success("STARTED")
                        } catch (e: Exception) {
                            result.error("INSTALL_FAILED", e.message, null)
                        }
                    }
                    "saveToGallery" -> {
                        val bytes = call.argument<ByteArray>("bytes")
                        val fileName = call.argument<String>("fileName") ?: "anime_image.jpg"
                        val mimeType = call.argument<String>("mimeType") ?: "image/jpeg"
                        if (bytes == null || bytes.isEmpty()) {
                            result.error("EMPTY", "Image bytes are empty", null)
                            return@setMethodCallHandler
                        }
                        try {
                            val savedPath = saveImageToPictures(bytes, fileName, mimeType)
                            result.success(savedPath)
                        } catch (e: Exception) {
                            result.error("SAVE_FAILED", e.message, null)
                        }
                    }
                    "canAuthenticateBiometric" -> {
                        val bm = BiometricManager.from(this)
                        val authenticators = BiometricManager.Authenticators.BIOMETRIC_STRONG or
                            BiometricManager.Authenticators.BIOMETRIC_WEAK or
                            BiometricManager.Authenticators.DEVICE_CREDENTIAL
                        val can = bm.canAuthenticate(authenticators) == BiometricManager.BIOMETRIC_SUCCESS
                        result.success(can)
                    }
                    "authenticateBiometric" -> {
                        val title = call.argument<String>("title") ?: "身份验证"
                        val subtitle = call.argument<String>("subtitle") ?: "请验证指纹或设备锁以继续"
                        runOnUiThread {
                            try {
                                val executor = ContextCompat.getMainExecutor(this)
                                val prompt = BiometricPrompt(
                                    this,
                                    executor,
                                    object : BiometricPrompt.AuthenticationCallback() {
                                        override fun onAuthenticationSucceeded(
                                            authResult: BiometricPrompt.AuthenticationResult
                                        ) {
                                            result.success(true)
                                        }

                                        override fun onAuthenticationError(
                                            errorCode: Int,
                                            errString: CharSequence
                                        ) {
                                            result.success(false)
                                        }

                                        override fun onAuthenticationFailed() {
                                            // System prompt lets user retry
                                        }
                                    }
                                )
                                val promptInfo = BiometricPrompt.PromptInfo.Builder()
                                    .setTitle(title)
                                    .setSubtitle(subtitle)
                                    .setAllowedAuthenticators(
                                        BiometricManager.Authenticators.BIOMETRIC_STRONG or
                                            BiometricManager.Authenticators.BIOMETRIC_WEAK or
                                            BiometricManager.Authenticators.DEVICE_CREDENTIAL
                                    )
                                    .build()
                                prompt.authenticate(promptInfo)
                            } catch (e: Exception) {
                                result.error("BIO_ERROR", e.message, null)
                            }
                        }
                    }
                    "openPixivLogin" -> {
                        val loginUrl = call.argument<String>("loginUrl")
                        if (loginUrl.isNullOrBlank()) {
                            result.error("INVALID_URL", "loginUrl is empty", null)
                            return@setMethodCallHandler
                        }
                        pendingPixivResult?.success(null)
                        pendingPixivResult = result
                        val intent = Intent(this, PixivLoginActivity::class.java).apply {
                            putExtra(PixivLoginActivity.EXTRA_LOGIN_URL, loginUrl)
                        }
                        @Suppress("DEPRECATION")
                        startActivityForResult(intent, reqPixivLogin)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == reqPixivLogin) {
            val cb = pendingPixivResult
            pendingPixivResult = null
            if (resultCode == RESULT_OK) {
                val code = data?.getStringExtra(PixivLoginActivity.EXTRA_AUTH_CODE)
                cb?.success(code)
            } else {
                cb?.success(null)
            }
        }
    }

    private fun saveImageToPictures(bytes: ByteArray, fileName: String, mimeType: String): String {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val values = ContentValues().apply {
                put(MediaStore.Images.Media.DISPLAY_NAME, fileName)
                put(MediaStore.Images.Media.MIME_TYPE, mimeType)
                put(
                    MediaStore.Images.Media.RELATIVE_PATH,
                    "${Environment.DIRECTORY_PICTURES}/AnimeAggregator"
                )
                put(MediaStore.Images.Media.IS_PENDING, 1)
            }
            val resolver = applicationContext.contentResolver
            val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("MediaStore insert returned null")
            resolver.openOutputStream(uri)?.use { out ->
                out.write(bytes)
                out.flush()
            }
            values.clear()
            values.put(MediaStore.Images.Media.IS_PENDING, 0)
            resolver.update(uri, values, null, null)
            return "Pictures/AnimeAggregator/$fileName"
        } else {
            val dir = File(
                Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES),
                "AnimeAggregator"
            )
            if (!dir.exists()) dir.mkdirs()
            val outFile = File(dir, fileName)
            FileOutputStream(outFile).use { it.write(bytes) }
            return outFile.absolutePath
        }
    }
}
