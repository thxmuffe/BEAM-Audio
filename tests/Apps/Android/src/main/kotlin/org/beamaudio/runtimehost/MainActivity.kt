package org.beamaudio.runtimehost

import android.app.Activity
import android.os.Bundle
import android.util.Log
import android.widget.ScrollView
import android.widget.TextView
import org.beamaudio.runtime.BeamRuntime
import org.json.JSONObject
import java.io.File
import java.security.SecureRandom
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

/** Starts Erlang, asks it for one snapshot and shows what came back. */
class MainActivity : Activity() {
    private lateinit var text: TextView

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        text = TextView(this).apply { setPadding(32, 96, 32, 32) }
        setContentView(ScrollView(this).apply { addView(text) })
    }

    // Mob saw Erlang abort when it started during the app's first drawing pass,
    // so wait until the window is shown.
    override fun onWindowFocusChanged(focused: Boolean) {
        super.onWindowFocusChanged(focused)
        if (focused && started.compareAndSet(false, true)) thread(name = "bridge") {
            try { talk() } catch (error: Exception) { show("FAILED $error") }
        }
    }

    private fun talk() {
        // A new Device every time: its key exists only in this process.
        val seed = ByteArray(32).also(SecureRandom()::nextBytes).joinToString("") { "%02x".format(it) }
        val state = File(filesDir, "state").apply { deleteRecursively() }
        val begun = System.nanoTime()
        val socket = BeamRuntime.start(applicationContext, seed, state)
        show("Erlang connected after ${(System.nanoTime() - begun) / 1_000_000} ms")
        val request = JSONObject().put("method", "snapshot").put("request_id", "host-1")
        socket.getOutputStream().write("$request\n".toByteArray())
        socket.getInputStream().bufferedReader().forEachLine { line ->
            val reply = JSONObject(line)
            if (reply.optString("request_id") == "host-1") show("SNAPSHOT $line")
        }
        show("Erlang closed the bridge")
    }

    private fun show(line: String) {
        line.chunked(3000).forEach { Log.i("BeamHost", it) } // logcat cuts long lines
        runOnUiThread { text.append("$line\n\n") }
    }

    private companion object { val started = AtomicBoolean() }
}
