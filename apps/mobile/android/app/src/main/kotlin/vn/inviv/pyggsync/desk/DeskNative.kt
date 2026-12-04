package vn.inviv.pyggsync.desk

/**
 * Remote desktop receiver in Rust (native/desk/android-rx, libdesk_rx.so). Holds no keys: Dart signs
 * the offer and checks the PC's signed answer before [nativeAccept] (docs/remote-desktop/12).
 * Only builds made with the remote desktop library include it; [available] says whether it loaded.
 */
object DeskNative {
    val available: Boolean = try { System.loadLibrary("desk_rx"); true } catch (_: Throwable) { false }

    /** turn: "" or "host:port\nuser\npass". Returns "handle\noffer". Throws on failure. */
    @JvmStatic external fun nativePrepare(turn: String, relayOnly: Boolean): String
    /** The answer Dart has verified, for the offer [handle] names. 0 ok; throws on failure. */
    @JvmStatic external fun nativeAccept(handle: Long, answer: String): Int
    /** Next H.264 access unit: length, 0 on timeout (1 s), -1 when the session ended, -(needed) if [buf] is too small. */
    @JvmStatic external fun nativeNext(buf: ByteArray, meta: LongArray): Int
    @JvmStatic external fun nativeRequestIdr()
    /** Stops [handle]'s session (0: whatever runs); an old handle is ignored. */
    @JvmStatic external fun nativeStop(handle: Long)
    /** "connected,closed,path,frames,cursorX,cursorY,cursorVisible,channels", or "" without a session. */
    @JvmStatic external fun nativeState(): String
    /** The PC's display list (JSON), "" until it arrives. */
    @JvmStatic external fun nativeDisplays(): String
    /** Queues a message for the PC: channel 0 = ctl (ordered), 1 = move (newest only). 0 queued, -1 refused. */
    @JvmStatic external fun nativeSend(channel: Int, data: ByteArray): Int
    /** The pointer's shape: width, height, hot x, hot y (u16 little-endian), then RGBA; empty until one arrived. */
    @JvmStatic external fun nativeCursorShape(): ByteArray
    /** Unlocking: sequence (u64 LE) + the newest 134/135 message, empty until one arrived. */
    @JvmStatic external fun nativeUnlock(): ByteArray
}
