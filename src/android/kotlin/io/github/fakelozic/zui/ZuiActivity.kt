// The Java side of a zui app on Android (src/android/root.zig says why it exists).
//
// A NativeActivity that tells the native library what only Java can know, and does what only
// Java can do:
//   - insets and the system's gesture strips: edge-to-edge is enforced from target SDK 36, and
//     the NDK has no insets call;
//   - back: from target SDK 36 the back key never reaches the app; an OnBackInvokedCallback is
//     registered only while the app asks for back, so the system's predictive back plays otherwise;
//   - haptics through the view (no permission; the person's touch-feedback setting applies);
//   - the bars' icon colour, keeping the screen on;
//   - the density, the dark theme and whether animations are off, again on every change.
// The library asks for things through a pipe the main looper watches: two bytes each, an op and
// a value (root.zig's `Op`). Nothing here holds a reference the library could outlive.

package io.github.fakelozic.zui

import android.animation.ValueAnimator
import android.app.NativeActivity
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
import java.io.FileDescriptor

open class ZuiActivity : NativeActivity() {
    private var commands: ParcelFileDescriptor? = null
    private var backHeld = false
    private val back = OnBackInvokedCallback { nativeBack() }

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
        while (i + 1 < n) {
            val value = buf[i + 1].toInt() and 0xff
            when (buf[i].toInt()) {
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
            }
            i += 2
        }
        return MessageQueue.OnFileDescriptorEventListener.EVENT_INPUT or MessageQueue.OnFileDescriptorEventListener.EVENT_ERROR
    }

    private fun holdBack(on: Boolean) {
        if (on == backHeld) return
        backHeld = on
        if (on) {
            onBackInvokedDispatcher.registerOnBackInvokedCallback(OnBackInvokedDispatcher.PRIORITY_DEFAULT, back)
        } else {
            onBackInvokedDispatcher.unregisterOnBackInvokedCallback(back)
        }
    }

    private external fun nativeConfig(density: Float, night: Boolean, motion: Boolean)
    private external fun nativeInsets(
        left: Int, top: Int, right: Int, bottom: Int,
        gestureLeft: Int, gestureTop: Int, gestureRight: Int, gestureBottom: Int,
    )
    private external fun nativeBack()
    private external fun nativeCommands(): Int

    private companion object {
        const val OP_HAPTIC = 1
        const val OP_BACK = 2
        const val OP_BARS = 3
        const val OP_KEEP_ON = 4
    }
}
