package com.looper.music

import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/// Switches the home screen icon by enabling one <activity-alias> from
/// AndroidManifest.xml and disabling the rest.
class LauncherIcons(private val context: Context) {
    companion object {
        const val CHANNEL = "com.looper.music/launcher_icon"
        private const val DEFAULT = "default"

        // Never rename or remove one: see the manifest.
        private val aliases = mapOf(
            DEFAULT to "com.looper.music.LauncherDefault",
            "lime_peek" to "com.looper.music.LauncherLimePeek",
            "white_peek" to "com.looper.music.LauncherWhitePeek",
            "red_peek" to "com.looper.music.LauncherRedPeek",
            "dark_peek" to "com.looper.music.LauncherDarkPeek",
            "lime_headphones" to "com.looper.music.LauncherLimeHeadphones",
            "white_headphones" to "com.looper.music.LauncherWhiteHeadphones",
            "red_headphones" to "com.looper.music.LauncherRedHeadphones",
            "dark_headphones" to "com.looper.music.LauncherDarkHeadphones",
            "light_play" to "com.looper.music.LauncherLightPlay",
            "dark_play" to "com.looper.music.LauncherDarkPlay",
            "lime_play" to "com.looper.music.LauncherLimePlay",
            "red_play" to "com.looper.music.LauncherRedPlay",
            "classic_note" to "com.looper.music.LauncherClassicNote",
            "classic_vinyl" to "com.looper.music.LauncherClassicVinyl",
            "classic_dark" to "com.looper.music.LauncherClassicDark",
            "classic_white" to "com.looper.music.LauncherClassicWhite",
        )
    }

    fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val pm = context.packageManager
        fun component(cls: String) = ComponentName(context.packageName, cls)
        when (call.method) {
            "getIcon" -> {
                val active = aliases.entries.firstOrNull { (id, cls) ->
                    when (pm.getComponentEnabledSetting(component(cls))) {
                        PackageManager.COMPONENT_ENABLED_STATE_ENABLED -> true
                        // Unset: the manifest default, only LauncherDefault.
                        PackageManager.COMPONENT_ENABLED_STATE_DEFAULT -> id == DEFAULT
                        else -> false
                    }
                }?.key ?: DEFAULT
                result.success(active)
            }
            "setIcon" -> {
                val target = aliases[call.argument<String>("id") ?: DEFAULT]
                if (target == null) {
                    result.error("INVALID_ICON", "Unknown icon", null)
                    return
                }
                try {
                    // Enable the new one first so there is always a launcher entry.
                    pm.setComponentEnabledSetting(
                        component(target),
                        PackageManager.COMPONENT_ENABLED_STATE_ENABLED,
                        PackageManager.DONT_KILL_APP,
                    )
                    for (cls in aliases.values) {
                        if (cls == target) continue
                        pm.setComponentEnabledSetting(
                            component(cls),
                            PackageManager.COMPONENT_ENABLED_STATE_DISABLED,
                            PackageManager.DONT_KILL_APP,
                        )
                    }
                    result.success(null)
                } catch (e: Exception) {
                    result.error("SET_ICON_FAILED", e.message, null)
                }
            }
            else -> result.notImplemented()
        }
    }
}
