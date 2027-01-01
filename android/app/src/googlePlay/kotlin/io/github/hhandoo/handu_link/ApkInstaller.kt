package io.github.hhandoo.handu_link

import android.app.Activity
import io.flutter.plugin.common.MethodChannel
import java.io.File

/** The Google Play build installs nothing: Google Play updates it. */
object ApkInstaller {
    @Suppress("UNUSED_PARAMETER")
    fun install(activity: Activity, apk: File, result: MethodChannel.Result) = result.notImplemented()
}
