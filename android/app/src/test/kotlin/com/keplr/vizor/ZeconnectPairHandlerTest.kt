package com.keplr.vizor

import android.app.Activity
import android.content.Intent
import android.view.WindowManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import java.nio.ByteBuffer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.mockito.ArgumentCaptor
import org.mockito.ArgumentMatchers.eq
import org.mockito.Mockito.mock
import org.mockito.Mockito.verify
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** The Android side of a zeconnect handoff, driven through its channel. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30, 33], manifest = Config.NONE)
class ZeconnectPairHandlerTest {
    private val codec = StandardMethodCodec.INSTANCE
    private val sent = mutableListOf<Any?>()
    private lateinit var activity: Activity
    private lateinit var handler: ZeconnectPairHandler
    private lateinit var dart: BinaryMessenger.BinaryMessageHandler

    @Before fun setUp() {
        activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val messenger = mock(BinaryMessenger::class.java) { call ->
            if (call.method.name == "send") {
                val message = call.arguments[1] as ByteBuffer
                message.flip()
                sent += codec.decodeMethodCall(message).arguments
            }
            null
        }
        handler = ZeconnectPairHandler(messenger, activity)
        val captor = ArgumentCaptor.forClass(BinaryMessenger.BinaryMessageHandler::class.java)
        verify(messenger).setMessageHandler(eq("com.keplr.vizor/zeconnect_handoff"), captor.capture())
        dart = captor.value
    }

    private fun call(method: String, arguments: Any? = null) =
        dart.onMessage(codec.encodeMethodCall(MethodCall(method, arguments)).also { it.flip() }) {}

    private fun pair(extra: String?, from: String? = null) {
        ZeconnectPairHandler.noteLauncher(extra, from)
        handler.capture(Intent(ZeconnectPairHandler.ACTION).putExtra(ZeconnectPairHandler.EXTRA, extra))
    }

    private fun offer(c: Char) = "zeconnect1:" + c.toString().repeat(170)

    private fun delivered(extra: String?, from: String? = null) = mapOf("extra" to extra, "from" to from)

    @Test fun `two offers held for Dart are both delivered, so that it refuses both`() {
        pair(offer('A'), "org.example.one")
        pair(offer('B'), "org.example.two")
        pair(offer('C'), "org.example.three")
        assertTrue(sent.isEmpty())
        call("ready")
        assertEquals(
            listOf(delivered(offer('A'), "org.example.one"), delivered(offer('B'), "org.example.two")),
            sent,
        )
    }

    @Test fun `what is no offer does not replace a held one, and the same offer twice is one`() {
        pair("zeconnect1w")
        pair(offer('A'), "org.example.one")
        pair(offer('A'), "org.example.one")
        pair("zeconnect1w")
        pair(null)
        pair("zeconnect1:short")
        call("ready")
        assertEquals(listOf(delivered(offer('A'), "org.example.one")), sent)
        // Once Dart is ready each is delivered as it comes.
        pair("zeconnect1w")
        assertEquals(delivered("zeconnect1w"), sent.last())
    }

    @Test fun `the newest of what is no offer is held`() {
        pair("junk")
        pair("zeconnect1w")
        call("ready")
        assertEquals(listOf(delivered("zeconnect1w")), sent)
    }

    @Test fun `taps under another window are dropped only while an approval is shown`() {
        shadowOf(activity.application).grantPermissions("android.permission.HIDE_OVERLAY_WINDOWS")
        val decor = activity.window.decorView
        assertFalse(decor.filterTouchesWhenObscured)
        call("approvalShown", mapOf("shown" to true))
        assertTrue(decor.filterTouchesWhenObscured)
        assertEquals(hides(true), hideOverlays())
        call("approvalShown", mapOf("shown" to false))
        assertFalse(decor.filterTouchesWhenObscured)
        assertEquals(hides(false), hideOverlays())
    }

    /** Below Android 12 a window cannot ask for it. */
    private fun hides(shown: Boolean) = shown && android.os.Build.VERSION.SDK_INT >= 31

    /** SYSTEM_FLAG_HIDE_NON_SYSTEM_OVERLAY_WINDOWS, as setHideOverlayWindows sets it. */
    private fun hideOverlays(): Boolean {
        val flags = WindowManager.LayoutParams::class.java.getField("privateFlags").getInt(activity.window.attributes)
        return flags and (1 shl 19) != 0
    }
}
