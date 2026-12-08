package com.personal.lantransfer.lan_transfer

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.MediaStore
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID

// Camera apps only get temporary access to the file they are writing.
class ChatCameraFileProvider : FileProvider()

internal class ChatCapture(private val activity: Activity) {
    companion object {
        const val PERMISSION_REQUEST = 8232
        const val CAPTURE_REQUEST = 8233
        private const val URI_FLAGS = Intent.FLAG_GRANT_READ_URI_PERMISSION or
            Intent.FLAG_GRANT_WRITE_URI_PERMISSION
    }

    private class Request(val video: Boolean, val result: MethodChannel.Result) {
        var output: File? = null
        var uri: Uri? = null
    }

    private val cache get() = File(activity.cacheDir, "outgoing_cache")
    private var pending: Request? = null

    fun start(video: Boolean, result: MethodChannel.Result) {
        if (pending != null) {
            result.error("capture_busy", "相机已经打开，请先完成当前拍摄", null)
            return
        }
        val request = Request(video, result)
        pending = request
        if (activity.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            launch(request)
        } else {
            activity.requestPermissions(arrayOf(Manifest.permission.CAMERA), PERMISSION_REQUEST)
        }
    }

    fun onPermissionResult(granted: Boolean) {
        val request = pending ?: return
        if (granted) {
            launch(request)
        } else {
            pending = null
            request.result.error("camera_denied", "请在手机设置中允许猛人快传使用相机", null)
        }
    }

    @Suppress("DEPRECATION")
    private fun launch(request: Request) {
        val action = if (request.video) MediaStore.ACTION_VIDEO_CAPTURE else MediaStore.ACTION_IMAGE_CAPTURE
        val extension = if (request.video) ".mp4" else ".jpg"
        try {
            val staging = File(cache, "camera")
            staging.mkdirs()
            val output = File.createTempFile("capture_", extension, staging)
            request.output = output
            val uri = FileProvider.getUriForFile(activity, "${activity.packageName}.chatcamera", output)
            request.uri = uri
            val intent = Intent(action).apply {
                putExtra(MediaStore.EXTRA_OUTPUT, uri)
                clipData = ClipData.newRawUri("chat capture", uri)
                addFlags(URI_FLAGS)
            }
            activity.startActivityForResult(intent, CAPTURE_REQUEST)
        } catch (_: ActivityNotFoundException) {
            fail(request, "no_camera", "手机没有可用的拍摄应用")
        } catch (_: SecurityException) {
            fail(request, "camera_denied", "请在手机设置中允许猛人快传使用相机")
        } catch (_: Exception) {
            fail(request, "camera_failed", "无法打开相机或创建拍摄文件，请重试")
        }
    }

    fun onCaptureResult(confirmed: Boolean) {
        val request = pending ?: return
        pending = null
        try {
            if (!confirmed) {
                request.result.success(null)
                return
            }
            val output = request.output
            if (output == null || output.length() == 0L) {
                request.result.error("capture_empty", "相机没有返回可发送的文件", null)
                return
            }
            val label = if (request.video) "视频" else "照片"
            val time = SimpleDateFormat("yyyyMMdd_HHmmss", Locale.ROOT).format(Date())
            val id = UUID.randomUUID().toString().take(8)
            val destination = File(cache, "${label}_${time}_$id.${output.extension}")
            if (!output.renameTo(destination)) {
                request.result.error("capture_save_failed", "无法保存拍摄文件，请重试", null)
                return
            }
            request.result.success(destination.absolutePath)
        } finally {
            cleanUp(request)
        }
    }

    fun cancel() {
        val request = pending ?: return
        pending = null
        cleanUp(request)
        request.result.success(null)
    }

    private fun fail(request: Request, code: String, message: String) {
        pending = null
        cleanUp(request)
        request.result.error(code, message, null)
    }

    private fun cleanUp(request: Request) {
        request.uri?.let { activity.revokeUriPermission(it, URI_FLAGS) }
        request.output?.delete()
    }
}
