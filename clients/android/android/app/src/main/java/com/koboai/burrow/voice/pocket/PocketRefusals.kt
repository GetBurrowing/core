package com.koboai.burrow.voice.pocket

import android.content.Context
import android.content.SharedPreferences
import androidx.core.content.edit
import com.koboai.burrow.BuildConfig
import java.io.File

/**
 * The Pocket voices whose output failed [PocketSpeechCheck] on this phone
 * (task 01a22e7c stage 1), so a refused voice is not tried again every turn.
 *
 * Kept in SharedPreferences [PREFS] as `refused:<voice>` =
 * `<versionCode>:<voice file sha256>`. A refusal clears only when either
 * changes: an app update (which may fix the cause) or a different voice file
 * on disk (a fresh download). Nothing else clears it, not a relaunch.
 */
class PocketRefusals(
    private val prefs: SharedPreferences,
    private val versionCode: Long,
    /** SHA-256 of the voice's file as it is on disk; null when it is absent. */
    private val fileSha: (PocketVoice) -> String?,
) {
    /** Remembers that [voice]'s output was refused (stage 2 calls this on `stopped`/`refused`). */
    fun record(voice: PocketVoice) {
        prefs.edit { putString(key(voice), stamp(voice)) }
    }

    /** True while the refusal recorded for [voice] still holds; a stale one (other build or file) is dropped. */
    fun refused(voice: PocketVoice): Boolean {
        val stored = prefs.getString(key(voice), null) ?: return false
        if (stored == stamp(voice)) return true
        prefs.edit { remove(key(voice)) }
        return false
    }

    private fun stamp(voice: PocketVoice): String = "$versionCode:${fileSha(voice) ?: "absent"}"

    companion object {
        const val PREFS = "burrow_voice_pocket"

        fun key(voice: PocketVoice): String = "refused:${voice.name}"

        /** The real one: this build's versionCode, and the voice file under [directory], hashed once per size and mtime. */
        fun forContext(
            context: Context,
            directory: File,
        ): PocketRefusals {
            val cache = mutableMapOf<String, Pair<Pair<Long, Long>, String>>()
            return PocketRefusals(
                context.getSharedPreferences(PREFS, Context.MODE_PRIVATE),
                BuildConfig.VERSION_CODE.toLong(),
            ) { voice ->
                val file = File(directory, voice.file.path)
                if (!file.isFile) {
                    null
                } else {
                    val stamp = file.length() to file.lastModified()
                    cache[voice.name]?.takeIf { it.first == stamp }?.second
                        ?: PocketModelStore.sha256(file).also { cache[voice.name] = stamp to it }
                }
            }
        }
    }
}
