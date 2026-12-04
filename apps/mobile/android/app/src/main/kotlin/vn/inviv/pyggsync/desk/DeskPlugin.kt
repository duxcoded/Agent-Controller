package vn.inviv.pyggsync.desk

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import android.view.Choreographer
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/**
 * Remote desktop viewer (docs/remote-desktop/12): the Rust receiver hands H.264 access units, MediaCodec
 * decodes them onto a Flutter texture. Same decode path as the measured test app (native/desk/android-test):
 * low-latency decoder, newest frame wins at each vsync, decoder reopened when the stream grows or fails.
 *
 * Channel "vn.inviv.pyggsync/desk":
 *   available -> bool
 *   prepare {turn, relayOnly} -> {handle, offer}        (gathers up to 3 s, off the UI thread)
 *   accept {handle, answer} -> textureId                (the answer Dart verified)
 *   state -> {connected, closed, path, frames, rendered, width, height}
 *   stop {handle}
 */
class DeskPlugin(private val textures: TextureRegistry) : MethodChannel.MethodCallHandler {
    companion object {
        private const val TAG = "PyggDesk"
        fun register(engine: FlutterEngine) {
            MethodChannel(engine.dartExecutor.binaryMessenger, "vn.inviv.pyggsync/desk").setMethodCallHandler(DeskPlugin(engine.renderer))
        }
    }

    private val work = Executors.newSingleThreadExecutor()
    private val main = Handler(android.os.Looper.getMainLooper())
    private var session: Session? = null

    override fun onMethodCall(call: io.flutter.plugin.common.MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "available" -> result.success(DeskNative.available)
            "prepare" -> {
                if (!DeskNative.available) return result.error("unavailable", "remote desktop is not in this build", null)
                val turn = call.argument<String>("turn") ?: ""
                val relayOnly = call.argument<Boolean>("relayOnly") ?: false
                work.execute {
                    try {
                        val r = DeskNative.nativePrepare(turn, relayOnly)
                        val nl = r.indexOf('\n')
                        val handle = r.substring(0, nl).toLong()
                        main.post { result.success(mapOf("handle" to handle, "offer" to r.substring(nl + 1))) }
                    } catch (e: Throwable) {
                        main.post { result.error("prepare", e.message, null) }
                    }
                }
            }
            "accept" -> {
                val handle = (call.argument<Number>("handle") ?: 0).toLong()
                val answer = call.argument<String>("answer") ?: ""
                try {
                    DeskNative.nativeAccept(handle, answer)
                    session?.stop()
                    val s = Session(handle, textures.createSurfaceProducer())
                    session = s
                    s.start()
                    result.success(s.producer.id())
                } catch (e: Throwable) {
                    result.error("accept", e.message, null)
                }
            }
            "state" -> {
                val st = if (DeskNative.available) DeskNative.nativeState() else ""
                val p = st.split(',')
                val s = session
                result.success(mapOf(
                    "connected" to (p.getOrNull(0) == "1"),
                    "closed" to (p.getOrNull(1) == "1" || (s != null && s.ended)),
                    "path" to (p.getOrNull(2) ?: "unknown"),
                    "frames" to (p.getOrNull(3)?.toLongOrNull() ?: 0L),
                    "rendered" to (s?.rendered ?: 0L),
                    "width" to (s?.width ?: 0),
                    "height" to (s?.height ?: 0),
                    "cursorX" to (p.getOrNull(4)?.toIntOrNull() ?: 0),
                    "cursorY" to (p.getOrNull(5)?.toIntOrNull() ?: 0),
                    "cursorVisible" to (p.getOrNull(6) == "1"),
                    "channels" to (p.getOrNull(7) == "1"),
                    "shapeSeq" to (p.getOrNull(8)?.toLongOrNull() ?: 0L),
                    "textFocus" to (p.getOrNull(9) == "1"),
                    "focusSeq" to (p.getOrNull(10)?.toLongOrNull() ?: 0L),
                    "pcState" to (p.getOrNull(11)?.toIntOrNull() ?: 0),
                ))
            }
            "displays" -> result.success(if (DeskNative.available) DeskNative.nativeDisplays() else "")
            "cursorShape" -> result.success(if (DeskNative.available) DeskNative.nativeCursorShape() else ByteArray(0))
            "unlock" -> result.success(if (DeskNative.available) DeskNative.nativeUnlock() else ByteArray(0))
            // Input and display choice for the PC (docs/remote-desktop/14); the PC validates everything.
            "send" -> {
                val ch = call.argument<Int>("channel") ?: 0
                val data = call.argument<ByteArray>("data") ?: ByteArray(0)
                result.success(if (DeskNative.available) DeskNative.nativeSend(ch, data) else -1)
            }
            "stop" -> {
                val handle = (call.argument<Number>("handle") ?: 0).toLong()
                val s = session
                if (s != null && (handle == 0L || s.handle == handle)) { s.stop(); session = null }
                if (DeskNative.available) DeskNative.nativeStop(handle)
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    /** One viewing session: the decode thread and the texture. */
    private class Session(val handle: Long, val producer: TextureRegistry.SurfaceProducer) {
        @Volatile var running = true
        @Volatile var ended = false
        @Volatile var rendered = 0L
        @Volatile var width = 0
        @Volatile var height = 0
        private val cbThread = HandlerThread("desk-codec").apply { start() }
        private val handler = Handler(cbThread.looper)
        private val inputs = LinkedBlockingQueue<Int>()
        @Volatile private var codec: MediaCodec? = null
        @Volatile private var codecFailed = false
        private var pendingIndex = -1
        private var choreographer: Choreographer? = null
        private val releaser = Executors.newSingleThreadExecutor()
        private val vsync = object : Choreographer.FrameCallback {
            override fun doFrame(frameTimeNanos: Long) {
                val c = codec
                if (pendingIndex >= 0 && c != null) {
                    try { c.releaseOutputBuffer(pendingIndex, true); rendered++ } catch (_: IllegalStateException) {}
                    pendingIndex = -1
                }
                if (running) choreographer?.postFrameCallback(this)
            }
        }
        private var net: Thread? = null

        fun start() {
            handler.post { choreographer = Choreographer.getInstance().also { it.postFrameCallback(vsync) } }
            net = Thread({ receive() }, "desk-net").also { it.start() }
        }

        fun stop() {
            running = false
            net?.interrupt()
            handler.post {
                choreographer?.removeFrameCallback(vsync)
                val c = codec
                codec = null
                try { c?.stop() } catch (_: Throwable) {}
                try { c?.release() } catch (_: Throwable) {}
                // Flutter's texture calls must run on the main thread.
                android.os.Handler(android.os.Looper.getMainLooper()).post { try { producer.release() } catch (e: Throwable) { Log.w(TAG, "texture release", e) } }
                cbThread.quitSafely()
            }
        }

        /** Opens a decoder for [w]x[h] on the texture's surface (on the codec thread). */
        private fun openCodec(w: Int, h: Int) {
            producer.setSize(w, h)
            width = w; height = h
            val c = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
            val fmt = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, w, h)
            fmt.setInteger(MediaFormat.KEY_PRIORITY, 0) // realtime
            fmt.setInteger(MediaFormat.KEY_MAX_WIDTH, (w + 15) / 16 * 16)
            fmt.setInteger(MediaFormat.KEY_MAX_HEIGHT, (h + 15) / 16 * 16)
            fmt.setInteger(MediaFormat.KEY_OPERATING_RATE, Short.MAX_VALUE.toInt())
            if (Build.VERSION.SDK_INT >= 30) fmt.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            c.setCallback(object : MediaCodec.Callback() {
                override fun onInputBufferAvailable(m: MediaCodec, i: Int) { if (m === codec) inputs.offer(i) }
                override fun onOutputBufferAvailable(m: MediaCodec, i: Int, info: MediaCodec.BufferInfo) {
                    if (m !== codec) return
                    // Newest frame wins: an older decoded frame still waiting for vsync is dropped.
                    if (pendingIndex >= 0) try { m.releaseOutputBuffer(pendingIndex, false) } catch (_: IllegalStateException) {}
                    pendingIndex = i
                }
                override fun onError(m: MediaCodec, e: MediaCodec.CodecException) { Log.w(TAG, "codec error", e); codecFailed = true }
                override fun onOutputFormatChanged(m: MediaCodec, f: MediaFormat) {}
            }, handler)
            c.configure(fmt, producer.surface, null, 0)
            c.setVideoScalingMode(MediaCodec.VIDEO_SCALING_MODE_SCALE_TO_FIT)
            codec = c
            c.start()
        }

        /** Replaces the decoder on the codec thread; a failed one is released in the background. */
        private fun reopen(w: Int, h: Int, failed: Boolean) {
            val done = java.util.concurrent.CountDownLatch(1)
            handler.post {
                try {
                    val old = codec
                    codec = null
                    pendingIndex = -1
                    inputs.clear()
                    if (old != null) {
                        if (failed) releaser.execute { try { old.release() } catch (_: Throwable) {} }
                        else try { old.release() } catch (_: Throwable) {}
                    }
                    try { openCodec(w, h) } catch (_: IllegalArgumentException) {
                        // The failed decoder still holds the surface: a fresh one from the producer.
                        producer.forcedNewSurface
                        openCodec(w, h)
                    }
                } catch (e: Throwable) { Log.w(TAG, "decoder reopen failed", e) }
                done.countDown()
            }
            done.await(8, TimeUnit.SECONDS)
            codecFailed = false
            if (failed) DeskNative.nativeRequestIdr()
        }

        private fun receive() {
            var buf = ByteArray(4 shl 20)
            val meta = LongArray(5)
            try {
                while (running) {
                    val len = DeskNative.nativeNext(buf, meta)
                    if (len == 0) continue
                    if (len == -1) break
                    if (len < 0) { buf = ByteArray(-len); continue }
                    // The first decoder is sized from the first SPS (it comes with the first IDR).
                    if (meta[3] > 0) {
                        val (sw, sh) = meta[3].toInt() to meta[4].toInt()
                        if (codec == null || sw > width || sh > height) reopen(sw, sh, false)
                        else if (sw != width || sh != height) { width = sw; height = sh }
                    }
                    val c = codec ?: continue
                    if (codecFailed) { reopen(width, height, true); continue }
                    val i = inputs.poll(200, TimeUnit.MILLISECONDS)
                    // A missed access unit breaks the P-frame chain: restart at the next IDR.
                    if (i == null) { DeskNative.nativeRequestIdr(); continue }
                    try {
                        val ib = c.getInputBuffer(i) ?: continue
                        ib.clear()
                        if (len > ib.capacity()) { c.queueInputBuffer(i, 0, 0, 0, 0); DeskNative.nativeRequestIdr(); continue }
                        ib.put(buf, 0, len)
                        c.queueInputBuffer(i, 0, len, System.nanoTime() / 1000, 0)
                    } catch (e: IllegalStateException) { reopen(width, height, true) }
                }
            } catch (_: InterruptedException) {
            } catch (e: Throwable) {
                Log.w(TAG, "receive ended", e)
            } finally {
                ended = true
            }
        }
    }
}
