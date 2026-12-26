package dev.localfiles.localfiles

import android.content.Context
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor

/**
 * Uses one engine for the whole process. The server runs in Dart, so it must
 * outlive this activity when the person swipes the app away while sharing.
 */
class MainActivity : FlutterActivity() {
    override fun provideFlutterEngine(context: Context): FlutterEngine {
        val cache = FlutterEngineCache.getInstance()
        return cache.get(ENGINE) ?: FlutterEngine(context.applicationContext).also { engine ->
            PhoneBridge.attach(context.applicationContext, engine)
            engine.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint.createDefault(),
            )
            cache.put(ENGINE, engine)
        }
    }

    override fun onStart() {
        super.onStart()
        PhoneBridge.activity = this
    }

    override fun onDestroy() {
        if (PhoneBridge.activity === this) PhoneBridge.activity = null
        super.onDestroy()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == PhoneBridge.NOTIFICATIONS) PhoneBridge.notificationsAnswered()
    }

    override fun shouldDestroyEngineWithHost(): Boolean = false

    private companion object {
        const val ENGINE = "main"
    }
}
