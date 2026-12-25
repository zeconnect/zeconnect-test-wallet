package com.keplr.vizor

import android.app.Activity
import android.content.Intent
import android.os.Build
import android.os.Bundle

/**
 * The exported entry for zeconnect same-device pairing (zeconnect CONNECT
 * §2.1). Another app starts it inside that app's own task; it hands only the
 * `zeconnect.extra.OFFER` String on to [MainActivity] in Vizor's task, so the
 * offer reaches the running wallet rather than a second copy of it, and
 * finishes. Nothing else of the incoming intent is passed on.
 *
 * On Android 14 and later it also notes the package that started it, when
 * that app shared its identity (`getLaunchedFromPackage`), for the return
 * of §2.2. A fresh instance per intent, so the value names this intent's
 * sender. It stays in this process ([ZeconnectPairHandler.noteLauncher]),
 * never in an intent: MainActivity is exported, and an extra could be forged.
 */
class ZeconnectPairActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null && intent?.action == ZeconnectPairHandler.ACTION) {
            val offer = intent.getStringExtra(ZeconnectPairHandler.EXTRA)
            val from = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) launchedFromPackage else null
            ZeconnectPairHandler.noteLauncher(offer, from?.takeIf { it != packageName })
            val forward = Intent(this, MainActivity::class.java)
                .setAction(ZeconnectPairHandler.ACTION)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            intent.getStringExtra(ZeconnectPairHandler.EXTRA)?.let {
                forward.putExtra(ZeconnectPairHandler.EXTRA, it)
            }
            startActivity(forward)
        }
        finish()
    }
}
