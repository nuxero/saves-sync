package dev.hectorzelaya.save_sync

import dev.hectorzelaya.save_sync.saf.SafPlugin
import dev.hectorzelaya.save_sync.secrets.SecretsPlugin
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        flutterEngine.plugins.add(SafPlugin())
        flutterEngine.plugins.add(SecretsPlugin())
    }
}
