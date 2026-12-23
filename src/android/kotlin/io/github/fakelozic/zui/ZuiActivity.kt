// The Java side of a zui app on Android (src/android/root.zig says why it exists).
//
// A NativeActivity that tells the native library what only Java can know, and does what only
// Java can do:
//   - insets and the system's gesture strips: edge-to-edge is enforced from target SDK 36, and
//     the NDK has no insets call;
//   - back: from target SDK 36 the back key never reaches the app; an OnBackInvokedCallback is
//     registered only while the app asks for back, so the system's predictive back plays otherwise.
//     Android 12 has no such callback, and calls `onBackPressed`;
//   - haptics through the view (no permission; the person's touch-feedback setting applies);
//   - the bars' icon colour, keeping the screen on, turning it, and the clipboard;
//   - which way the panel lies, so frames can be laid out along it (present.zig);
//   - the density, the dark theme and whether animations are off, again on every change. Nothing
//     tells an app that animations were turned off, so that is asked each time it comes back.
// The library asks for things through a pipe the main looper watches: two bytes each, an op and
// a value (root.zig's `Op`), and for the clipboard the text's bytes. Nothing here holds a
// reference the library could outlive.

package io.github.fakelozic.zui

import android.animation.ValueAnimator
import android.app.Activity
import android.app.NativeActivity
import android.content.ClipData
import android.content.ClipboardManager
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.os.Build
import android.os.Bundle
import android.os.Looper
import android.os.MessageQueue
import android.os.ParcelFileDescriptor
import android.system.ErrnoException
import android.system.Os
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.window.OnBackInvokedCallback
import android.window.OnBackInvokedDispatcher
import java.io.ByteArrayOutputStream
import java.io.FileDescriptor

open class ZuiActivity : NativeActivity() {
    private var commands: ParcelFileDescriptor? = null
    // A read may end anywhere: the op whose value hasn't come yet, and how much of a piece of text
    // is still to come.
    private var op = 0
    private var piece = 0
    private val copying = ByteArrayOutputStream()
    private var backHeld = false
    private var backCall: BackCall? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        // NativeActivity loads the library itself, but not where the JVM looks for `external`
        // functions: load it here first, by the name in the manifest.
        System.loadLibrary(libName())
        super.onCreate(savedInstanceState)
        sendConfig(resources.configuration)
        window.decorView.setOnApplyWindowInsetsListener { view, insets ->
            val i = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout())
            // Where an edge swipe is the system's (home, the shade), even with the bar hidden.
            val g = insets.getInsets(WindowInsets.Type.mandatorySystemGestures())
            nativeInsets(i.left, i.top, i.right, i.bottom, g.left, g.top, g.right, g.bottom)
            view.onApplyWindowInsets(insets)
        }
        val fd = nativeCommands()
        if (fd >= 0) {
            val pfd = ParcelFileDescriptor.adoptFd(fd)
            commands = pfd
            Looper.getMainLooper().queue.addOnFileDescriptorEventListener(
                pfd.fileDescriptor,
                MessageQueue.OnFileDescriptorEventListener.EVENT_INPUT or MessageQueue.OnFileDescriptorEventListener.EVENT_ERROR,
            ) { f, events -> onCommands(f, events) }
        }
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        // Android 12L on; before 16 the frames go another way anyway (present.zig).
        if (Build.VERSION.SDK_INT >= 32) window.rootSurfaceControl?.let {
            nativePanel(it.bufferTransformHint)
            it.addOnBufferTransformHintChangedListener { hint -> nativePanel(hint) }
        }
    }

    override fun onResume() {
        super.onResume()
        sendConfig(resources.configuration)
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        sendConfig(newConfig)
        super.onConfigurationChanged(newConfig)
    }

    override fun onDestroy() {
        commands?.let { Looper.getMainLooper().queue.removeOnFileDescriptorEventListener(it.fileDescriptor) }
        holdBack(false)
        super.onDestroy()
        // After the library has closed its end.
        commands?.close()
        commands = null
    }

    private fun libName(): String {
        val info = if (Build.VERSION.SDK_INT >= 33) {
            packageManager.getActivityInfo(componentName, PackageManager.ComponentInfoFlags.of(PackageManager.GET_META_DATA.toLong()))
        } else {
            @Suppress("DEPRECATION")
            packageManager.getActivityInfo(componentName, PackageManager.GET_META_DATA)
        }
        return info.metaData?.getString(META_DATA_LIB_NAME) ?: "main"
    }

    private fun sendConfig(config: Configuration) {
        nativeConfig(resources.displayMetrics.density, config.isNightModeActive, ValueAnimator.areAnimatorsEnabled())
    }

    private fun onCommands(fd: FileDescriptor, events: Int): Int {
        if (events and MessageQueue.OnFileDescriptorEventListener.EVENT_ERROR != 0) return 0
        val buf = ByteArray(64)
        val n = try {
            Os.read(fd, buf, 0, buf.size)
        } catch (e: ErrnoException) {
            return MessageQueue.OnFileDescriptorEventListener.EVENT_INPUT
        }
        // The library closed its end: stop watching.
        if (n <= 0) return 0
        var i = 0
        while (i < n) {
            if (piece > 0) {
                val len = minOf(piece, n - i)
                copying.write(buf, i, len)
                piece -= len
                i += len
            } else {
                val byte = buf[i++].toInt() and 0xff
                if (op == 0) {
                    op = byte
                } else {
                    val asked = op
                    op = 0
                    onCommand(asked, byte)
                }
            }
        }
        return MessageQueue.OnFileDescriptorEventListener.EVENT_INPUT or MessageQueue.OnFileDescriptorEventListener.EVENT_ERROR
    }

    private fun onCommand(asked: Int, value: Int) {
        when (asked) {
            OP_HAPTIC -> window.decorView.performHapticFeedback(value)
            OP_BACK -> holdBack(value != 0)
            OP_BARS -> {
                val light = WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS or WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS
                window.insetsController?.setSystemBarsAppearance(if (value != 0) light else 0, light)
            }
            OP_KEEP_ON -> if (value != 0) {
                window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            } else {
                window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            }
            OP_TURN -> requestedOrientation = value
            OP_COPY -> piece = value
            OP_COPIED -> {
                val words = String(copying.toByteArray(), Charsets.UTF_8)
                copying.reset()
                getSystemService(ClipboardManager::class.java)?.setPrimaryClip(ClipData.newPlainText(null, words))
            }
        }
    }

    private fun holdBack(on: Boolean) {
        if (on == backHeld) return
        backHeld = on
        if (Build.VERSION.SDK_INT < 33) return
        val call = backCall ?: BackCall(this) { nativeBack() }.also { backCall = it }
        call.hold(on)
    }

    @Deprecated("Android 12 has only this")
    override fun onBackPressed() {
        @Suppress("DEPRECATION")
        if (backHeld) nativeBack() else super.onBackPressed()
    }

    // Android 13 on. In a class of its own: Android 12 has no OnBackInvokedCallback, and an activity
    // that names one in a field can't even be made there.
    private class BackCall(private val activity: Activity, run: () -> Unit) {
        private val callback = OnBackInvokedCallback { run() }

        fun hold(on: Boolean) {
            val to = activity.onBackInvokedDispatcher
            if (on) {
                to.registerOnBackInvokedCallback(OnBackInvokedDispatcher.PRIORITY_DEFAULT, callback)
            } else {
                to.unregisterOnBackInvokedCallback(callback)
            }
        }
    }

    private external fun nativeConfig(density: Float, night: Boolean, motion: Boolean)
    private external fun nativeInsets(
        left: Int, top: Int, right: Int, bottom: Int,
        gestureLeft: Int, gestureTop: Int, gestureRight: Int, gestureBottom: Int,
    )
    private external fun nativePanel(hint: Int)
    private external fun nativeBack()
    private external fun nativeCommands(): Int

    private companion object {
        const val OP_HAPTIC = 1
        const val OP_BACK = 2
        const val OP_BARS = 3
        const val OP_KEEP_ON = 4
        const val OP_TURN = 5
        const val OP_COPY = 6
        const val OP_COPIED = 7
    }
}
