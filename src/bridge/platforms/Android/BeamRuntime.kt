package org.beamaudio.runtime

import android.content.Context
import android.net.LocalServerSocket
import android.net.LocalSocket
import android.net.LocalSocketAddress
import android.os.Build
import android.system.ErrnoException
import android.system.Os
import java.io.File
import java.io.IOException
import java.util.zip.ZipInputStream
import kotlin.concurrent.thread

/**
 * Runs the Erlang Device inside the app process, as the iPhone app does.
 * Erlang connects back and exchanges one JSON object per line (ba_ios.erl). It
 * starts once per process and is never stopped separately.
 *
 * Every app on a phone can reach 127.0.0.1, so the connection is a socket file in
 * this app's private folder instead.
 */
object BeamRuntime {
    private external fun run(root: String, data: String, port: Int)

    /**
     * Blocks until Erlang connects; call it off the main thread. [identitySeed]
     * is the Device's private key as 64 hex digits: keep it out of code and logs.
     * [environment] adds the product's own settings; "%ROOT%" in a value is the
     * folder with the packaged runtime.
     */
    fun start(context: Context, identitySeed: String, stateDirectory: File,
              environment: Map<String, String> = emptyMap()): LocalSocket {
        System.loadLibrary("ba_beam")
        val root = unpack(context)
        stateDirectory.mkdirs()
        val socket = File(context.noBackupFilesDir, "bridge.sock").apply { delete() }
        Os.setenv("BA_IDENTITY_SEED", identitySeed, true)
        Os.setenv("BA_STATE_DIR", stateDirectory.path, true)
        Os.setenv("BA_PLATFORM", "android", true)
        Os.setenv("BA_DEVICE_NAME", Build.MODEL, true)
        Os.setenv("BA_BRIDGE_SOCKET", socket.path, true)
        Os.setenv("HOME", context.filesDir.path, true)
        environment.forEach { (name, value) -> Os.setenv(name, value.replace("%ROOT%", root.path), true) }
        // On Linux, Erlang looks up its own host name while booting, before ba_ios
        // can choose the lookup. Without this it would need the inet_gethost program.
        val lookup = File(root, "inetrc").apply { writeText("{lookup,[file]}.\n") }
        Os.setenv("ERL_INETRC", lookup.path, true)
        // Bound here and listening through LocalServerSocket: its own constructor
        // only makes abstract names, which are not protected by the folder.
        val bound = LocalSocket().apply { bind(LocalSocketAddress(socket.path, LocalSocketAddress.Namespace.FILESYSTEM)) }
        val listener = LocalServerSocket(bound.fileDescriptor)
        try {
            thread(name = "beam") { run(root.path, context.noBackupFilesDir.path, 0) }
            return accept(listener)
        } finally {
            listener.close()
            bound.close()
            socket.delete()
        }
    }

    /** Erlang is the only one who can connect; give up when it does not. */
    private fun accept(listener: LocalServerSocket): LocalSocket {
        val poll = android.system.StructPollfd().apply {
            fd = listener.fileDescriptor
            events = android.system.OsConstants.POLLIN.toShort()
        }
        val deadline = System.nanoTime() + 60_000_000_000
        while (true) {
            val left = (deadline - System.nanoTime()) / 1_000_000
            if (left <= 0) throw IOException("Erlang did not start.")
            try { if (Os.poll(arrayOf(poll), left.toInt()) > 0) return listener.accept() }
            catch (error: ErrnoException) { if (error.errno != android.system.OsConstants.EINTR) throw error }
        }
    }

    /** Erlang reads its modules from files, so each installed version is unpacked once. */
    private fun unpack(context: Context): File {
        val root = File(context.noBackupFilesDir, "runtime")
        val stamp = File(root, "installed.stamp")
        val installed = context.packageManager.getPackageInfo(context.packageName, 0).lastUpdateTime.toString()
        if (!stamp.exists() || stamp.readText() != installed) {
            root.deleteRecursively()
            ZipInputStream(context.assets.open("runtime.zip").buffered()).use { zip ->
                generateSequence { zip.nextEntry }.filter { !it.isDirectory }.forEach { entry ->
                    val file = File(root, entry.name)
                    file.parentFile!!.mkdirs()
                    file.outputStream().use { zip.copyTo(it) }
                }
            }
            stamp.writeText(installed)
        }
        // Erlang starts this helper program, and Android only runs programs from
        // the native library directory, whose path changes with every install.
        val helper = File(root, "erts-17.1.1/bin/erl_child_setup")
        helper.parentFile!!.mkdirs()
        helper.delete()
        Os.symlink(File(context.applicationInfo.nativeLibraryDir, "liberl_child_setup.so").path, helper.path)
        return root
    }
}
