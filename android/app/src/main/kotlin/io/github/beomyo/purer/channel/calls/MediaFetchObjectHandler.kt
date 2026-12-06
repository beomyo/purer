package io.github.beomyo.purer.channel.calls

import android.content.Context
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Handler
import android.os.Looper
import com.bumptech.glide.Glide
import io.github.beomyo.purer.channel.calls.Coresult.Companion.safe
import io.github.beomyo.purer.decoding.RegionFetcher
import io.github.beomyo.purer.glide.VideoThumbnailInfo
import io.github.beomyo.purer.storage.StorageUtils
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

class MediaFetchObjectHandler(private val context: Context) : MethodCallHandler {
    private val ioScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getVideoDuration" -> ioScope.launch { safe(call, result, ::getVideoDuration) }
            "clearDecoders" -> ioScope.launch { safe(call, result, ::clearDecoders) }
            "clearImageDiskCache" -> ioScope.launch { safe(call, result, ::clearImageDiskCache) }
            "clearImageMemoryCache" -> ioScope.launch { safe(call, result, ::clearImageMemoryCache) }
            else -> result.notImplemented()
        }
    }

    // Duration of a video the platform already probed while extracting its
    // thumbnail. A native 115/UC direct link is only valid with the headers it
    // was issued for, so when the probe has not happened yet the file is
    // opened here once (it is a small metadata read, not a download).
    private fun getVideoDuration(call: MethodCall, result: MethodChannel.Result) {
        val uri = call.argument<String>("uri")
        if (uri == null) {
            result.error("getVideoDuration-args", "missing arguments", null)
            return
        }
        val probed = VideoThumbnailInfo.duration(uri)
        if (probed != null) {
            result.success(probed.toInt())
            return
        }
        val parsed = Uri.parse(uri)
        if (parsed.scheme != "http" && parsed.scheme != "https") {
            result.success(null)
            return
        }
        val httpHeaders = (call.argument<Map<*, *>>("httpHeaders"))?.entries?.associate { it.key.toString() to it.value.toString() }
        val retriever = StorageUtils.openMetadataRetriever(context, parsed, httpHeaders)
        if (retriever == null) {
            result.success(null)
            return
        }
        try {
            val duration = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
            if (duration > 0) VideoThumbnailInfo.putDuration(uri, duration)
            result.success(duration.toInt())
        } finally {
            retriever.release()
        }
    }

    private fun clearDecoders(@Suppress("unused_parameter") call: MethodCall, result: MethodChannel.Result) {
        RegionFetcher.clearDecoders()
        result.success(null)
    }

    private fun clearImageDiskCache(@Suppress("unused_parameter") call: MethodCall, result: MethodChannel.Result) {
        Glide.get(context).clearDiskCache()
        result.success(null)
    }

    private fun clearImageMemoryCache(@Suppress("unused_parameter") call: MethodCall, result: MethodChannel.Result) {
        Handler(Looper.getMainLooper()).post {
            Glide.get(context).clearMemory()
        }
        result.success(null)
    }

    companion object {
        const val CHANNEL = "io.github.beomyo/purer/media_fetch_object"
    }
}