package com.keplr.vizor

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * zeconnect same-device pairing (zeconnect CONNECT §2.1): forwards the
 * `zeconnect.extra.OFFER` String extra of a `zeconnect.action.PAIR` intent to
 * Dart, which checks it. Only the newest intent is held until Dart is ready,
 * in memory only: the offer is a pairing secret.
 *
 * Same-device approval (§2.2): each offer goes to Dart with `from`, the
 * package [ZeconnectPairActivity] saw start it, or null. `returnTo` sends
 * the return text, or the wake of the §2.2 turns, to that package as the
 * explicit intent `zeconnect.action.RETURN`; `appLabel` names a package for the approval
 * screen.
 */
class ZeconnectPairHandler(messenger: BinaryMessenger, private val activity: Activity) {
    private val channel = MethodChannel(messenger, CHANNEL)
    private var dartReady = false
    private var pending: Map<String, String?>? = null

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "ready" -> {
                    dartReady = true
                    flush()
                    result.success(null)
                }
                "returnTo" -> {
                    val pkg = call.argument<String>("package")
                    val ret = call.argument<String>("retText")
                    if (pkg.isNullOrEmpty() || ret == null || !(RETURN_TEXT.matches(ret) || ret == WAKE_TEXT)) {
                        result.error("bad_args", "package and a return or wake text are required", null)
                    } else {
                        result.success(returnTo(pkg, ret))
                    }
                }
                "appLabel" -> {
                    val pkg = call.argument<String>("package")
                    result.success(pkg?.let { label(it) })
                }
                else -> result.notImplemented()
            }
        }
    }

    /**
     * Takes [intent] when it is a PAIR intent and removes the extra from it,
     * so the same intent object is never forwarded twice. A missing or
     * non-String extra is forwarded as null for Dart to refuse.
     */
    fun capture(intent: Intent?): Boolean {
        if (intent == null || intent.action != ACTION) return false
        if ((intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0) return false
        val extra = intent.getStringExtra(EXTRA)?.takeIf { it.length <= MAX_EXTRA_CHARS }
        intent.removeExtra(EXTRA)
        val from = takeLauncher(extra)
        pending = mapOf("extra" to extra, "from" to from)
        flush()
        return true
    }

    private fun flush() {
        val p = pending ?: return
        if (!dartReady) return
        pending = null
        channel.invokeMethod("onPair", p)
    }

    /**
     * "returned"; "notInstalled" when [pkg] has no activity for the return
     * action. The intent names the package and carries only the text.
     */
    private fun returnTo(pkg: String, ret: String): String {
        val intent = Intent(RETURN_ACTION).setPackage(pkg).putExtra(RETURN_EXTRA, ret)
        if (intent.resolveActivity(activity.packageManager) == null) return "notInstalled"
        return try {
            activity.startActivity(intent)
            "returned"
        } catch (_: ActivityNotFoundException) {
            "notInstalled"
        }
    }

    /** The app's label, or null when [pkg] is not visible here. */
    private fun label(pkg: String): String? = try {
        val pm = activity.packageManager
        pm.getApplicationLabel(pm.getApplicationInfo(pkg, 0)).toString()
    } catch (_: PackageManager.NameNotFoundException) {
        null
    }

    companion object {
        const val RETURN_ACTION = "zeconnect.action.RETURN"
        const val RETURN_EXTRA = "zeconnect.extra.RETURN"
        private val RETURN_TEXT = Regex("^zeconnect1r:[A-Za-z0-9_-]{43}$")
        /** The wake of §2.2: hands the app its turn; it carries nothing. */
        private const val WAKE_TEXT = "zeconnect1w"

        /** The newest (offer, launching package) [ZeconnectPairActivity] saw. */
        @Volatile private var launcher: Pair<String, String>? = null

        fun noteLauncher(offer: String?, pkg: String?) {
            launcher = if (offer != null && pkg != null) offer to pkg else null
        }

        /** The launcher noted for exactly [offer], once; null otherwise. */
        private fun takeLauncher(offer: String?): String? {
            val l = launcher
            launcher = null
            return if (offer != null && l != null && l.first == offer) l.second else null
        }

        const val ACTION = "zeconnect.action.PAIR"
        private const val CHANNEL = "com.keplr.vizor/zeconnect_handoff"
        const val EXTRA = "zeconnect.extra.OFFER"
        /** Memory bound only; Dart refuses anything over 645 characters. */
        private const val MAX_EXTRA_CHARS = 4096
    }
}
