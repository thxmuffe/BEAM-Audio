package org.beamaudio.runtime

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/**
 * The native audio engine inside the app process (adapters/Android/adapter.cpp),
 * and what only Android's Java side can tell it. Start it before [BeamRuntime]:
 * Erlang connects to its socket file, and without it reports that this Device
 * cannot play sound.
 */
object AudioEngine {
    enum class Kind { SPEAKER, MICROPHONE }

    /** The app's part: a foreground service, audio focus and permissions. Not on the main thread. */
    interface Host {
        /** Before the speaker or microphone opens: null, or why it may not, in words for the person. */
        fun open(kind: Kind): String?
        fun close(kind: Kind)
    }

    private lateinit var audio: AudioManager
    private lateinit var context: Context
    private lateinit var host: Host

    private external fun serve(socket: String, crash: String): String?
    /** Plays silence, in time, while another app has the sound. Not on the main thread. */
    external fun silence(on: Boolean)
    private external fun volumeSteps(presses: Int)

    /** Returns the settings that tell Erlang where the engine is; empty when it cannot run. */
    fun start(context: Context, host: Host): Map<String, String> {
        this.context = context
        this.host = host
        audio = context.getSystemService(AudioManager::class.java)
        val socket = File(context.noBackupFilesDir, "engine.sock").path
        val crash = File(context.noBackupFilesDir, "engine-crash.txt").path
        val failed = try {
            System.loadLibrary("ba_audio_engine")
            serve(socket, crash)
        } catch (error: UnsatisfiedLinkError) { error.message }
        if (failed != null) {
            Log.e("BEAM", "No audio engine: $failed")
            return emptyMap()
        }
        followVolume()
        return mapOf("BA_AUDIO_ENGINE_SOCKET" to socket, "BA_AUDIO_ENGINE_CRASH_FILE" to crash)
    }

    /** Called by the engine: one JSON question, one JSON answer. */
    @Suppress("unused")
    private fun answer(question: String): String {
        val asked = JSONObject(question)
        val op = asked.getString("op")
        return try {
            when (op) {
                "open" -> JSONObject.quote(host.open(kind(asked)).orEmpty().also { if (it.isEmpty()) inUse += kind(asked) })
                "close" -> { inUse -= kind(asked); host.close(kind(asked)); "null" }
                "outputs" -> outputs().toString()
                "volume" -> knob().toString()
                "set_volume" -> { setVolume(asked.getDouble("volume")); level().toString() }
                "device_type" -> if (context.resources.configuration.smallestScreenWidthDp >= 600) "\"tablet\"" else "\"phone\""
                else -> "null"
            }
        } catch (error: RuntimeException) {
            Log.e("BEAM", "Audio $op failed", error)
            when (op) {
                "open" -> JSONObject.quote("Android refused: ${error.message}")
                "outputs" -> "[]"
                "volume" -> """{"volume":-1,"muted":false,"gain_db":null}"""
                "set_volume" -> "-1"
                "device_type" -> "\"phone\""
                else -> "null"
            }
        }
    }
    private fun kind(asked: JSONObject) = Kind.valueOf(asked.getString("kind").uppercase())

    private const val MUSIC = AudioManager.STREAM_MUSIC
    private fun level() = audio.getStreamVolume(MUSIC).toDouble() / audio.getStreamMaxVolume(MUSIC)
    private fun setVolume(volume: Double) {
        quiet()
        audio.setStreamVolume(MUSIC, Math.round(volume * audio.getStreamMaxVolume(MUSIC)).toInt(), 0)
    }
    /** What the volume does to the signal, on the output Android most likely plays on. */
    private fun knob(): JSONObject {
        val type = devices().lastOrNull()?.type ?: AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
        val gain = audio.getStreamVolumeDb(MUSIC, audio.getStreamVolume(MUSIC), type)
        return JSONObject().put("volume", level()).put("muted", audio.isStreamMute(MUSIC))
            .put("gain_db", if (gain.isFinite()) gain.toDouble() else JSONObject.NULL)
    }

    // ---- Volume keys: each press while we play or record is also one step of the
    // Session's volume (ba_session_volume). Android tells where the volume went, not
    // which key was pressed; a slider moved as far counts as as many presses.
    private val inUse = java.util.concurrent.CopyOnWriteArraySet<Kind>()
    private val volumeThread by lazy { Handler(HandlerThread("volume").apply { start() }.looper) }
    @Volatile private var quietUntil = 0L
    /** Our own move, or an output with a volume of its own: no press. */
    private fun quiet() { quietUntil = SystemClock.elapsedRealtime() + 1000 }

    private fun followVolume() {
        audio.registerAudioDeviceCallback(object : AudioDeviceCallback() {
            override fun onAudioDevicesAdded(added: Array<out AudioDeviceInfo>) = quiet()
            override fun onAudioDevicesRemoved(removed: Array<out AudioDeviceInfo>) = quiet()
        }, volumeThread)
        context.registerReceiver(object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                if (intent.getIntExtra("android.media.EXTRA_VOLUME_STREAM_TYPE", -1) != MUSIC) return
                val now = intent.getIntExtra("android.media.EXTRA_VOLUME_STREAM_VALUE", -1)
                val before = intent.getIntExtra("android.media.EXTRA_PREV_VOLUME_STREAM_VALUE", -1)
                if (now >= 0 && before >= 0) moved(before, now)
            }
        }, IntentFilter("android.media.VOLUME_CHANGED_ACTION"), null, volumeThread)
    }
    private fun moved(before: Int, now: Int) {
        if (now == before || inUse.isEmpty() || SystemClock.elapsedRealtime() < quietUntil) return
        // The Session's volume has 16 steps, Android's 15 or more.
        val steps = Math.round((now - before) * 16f / audio.getStreamMaxVolume(MUSIC))
        volumeSteps(if (steps != 0) steps else if (now > before) 1 else -1)
    }
    /** A key pressed in the app's window. At its end the volume no longer moves, and
     *  Android tells nothing: there the key itself is the step. */
    fun volumeKey(up: Boolean) {
        if (inUse.isEmpty()) return
        val end = if (up) audio.getStreamMaxVolume(MUSIC) else audio.getStreamMinVolume(MUSIC)
        if (audio.getStreamVolume(MUSIC) == end) volumeThread.post { volumeSteps(if (up) 1 else -1) }
    }

    private val bluetooth = setOf(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, 26 /* BLE_HEADSET */, 27 /* BLE_SPEAKER */)
    private val hdmi = setOf(AudioDeviceInfo.TYPE_HDMI, AudioDeviceInfo.TYPE_HDMI_ARC, 29 /* HDMI_EARC */)
    private val wired = setOf(AudioDeviceInfo.TYPE_WIRED_HEADPHONES, AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_LINE_ANALOG,
        AudioDeviceInfo.TYPE_USB_DEVICE, AudioDeviceInfo.TYPE_USB_HEADSET, AudioDeviceInfo.TYPE_USB_ACCESSORY, AudioDeviceInfo.TYPE_DOCK)
    /** Where music can play; the phone's own speaker first. */
    private fun devices() = audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        .filter { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER || it.type in bluetooth || it.type in hdmi || it.type in wired }
        .sortedBy { it.type != AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
    private fun outputs() = JSONArray(devices().map {
        val own = it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
        JSONObject().put("device", it.id).put("id", if (own) "speaker" else "${it.type}:${it.address}:${it.productName}")
            .put("name", if (own) "Phone speaker" else it.productName.toString())
            .put("onboard", own).put("bluetooth", it.type in bluetooth).put("hdmi", it.type in hdmi).put("volume", level())
    })
}
