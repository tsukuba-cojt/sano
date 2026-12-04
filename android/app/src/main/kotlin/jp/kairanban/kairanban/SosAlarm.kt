package jp.kairanban.kairanban

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.Build
import android.util.Log
import kotlin.math.PI
import kotlin.math.min
import kotlin.math.sin

/**
 * 閉じこめられた人が、近くを探しに来た人へ居場所を知らせる音（長押しの SOS、docs/04 §4.7a）。
 *
 * 3.2 kHz（笛に近い、がれき越しに聞き取りやすい高さ）で、モールス符号の SOS
 * 「・・・ − − − ・・・」を繰り返す。アラームの音量を鳴らしている間だけ最大にし、
 * 止めたら元に戻す。マナーモードでも鳴る（アラームの音量で鳴らすため）。
 */
class SosAlarm(private val context: Context) {
    private var track: AudioTrack? = null
    private var savedVolume: Int? = null

    val isPlaying: Boolean
        get() = track != null

    fun start() {
        if (track != null) return
        val pcm = buildPattern()
        val audio = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
        if (audio != null) {
            try {
                savedVolume = audio.getStreamVolume(AudioManager.STREAM_ALARM)
                audio.setStreamVolume(
                    AudioManager.STREAM_ALARM,
                    audio.getStreamMaxVolume(AudioManager.STREAM_ALARM),
                    0,
                )
            } catch (e: SecurityException) {
                // おやすみモード中など、音量を変えられないことがある。そのまま鳴らす。
                Log.w(TAG, "アラームの音量を変えられません", e)
                savedVolume = null
            }
        }
        try {
            val created = createTrack(pcm.size * 2)
            created.write(pcm, 0, pcm.size)
            created.setLoopPoints(0, pcm.size, -1)
            created.play()
            track = created
        } catch (e: RuntimeException) {
            Log.w(TAG, "SOS の音を鳴らせません", e)
            restoreVolume()
        }
    }

    fun stop() {
        val current = track ?: return
        track = null
        try {
            current.stop()
        } catch (e: IllegalStateException) {
            Log.w(TAG, "SOS の音を止められません", e)
        }
        current.release()
        restoreVolume()
    }

    private fun restoreVolume() {
        val volume = savedVolume ?: return
        savedVolume = null
        val audio = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
        try {
            audio.setStreamVolume(AudioManager.STREAM_ALARM, volume, 0)
        } catch (e: SecurityException) {
            Log.w(TAG, "アラームの音量を戻せません", e)
        }
    }

    private fun createTrack(bytes: Int): AudioTrack {
        val attributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_ALARM)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()
        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(SAMPLE_RATE)
            .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
            .build()
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            AudioTrack.Builder()
                .setAudioAttributes(attributes)
                .setAudioFormat(format)
                .setBufferSizeInBytes(bytes)
                .setTransferMode(AudioTrack.MODE_STATIC)
                .build()
        } else {
            AudioTrack(attributes, format, bytes, AudioTrack.MODE_STATIC, AudioManager.AUDIO_SESSION_ID_GENERATE)
        }
    }

    companion object {
        private const val TAG = "SosAlarm"
        private const val SAMPLE_RATE = 44100
        private const val FREQUENCY = 3200.0

        /** 鳴らす長さと休む長さ（秒）の並び。true が鳴らす。 */
        private val PATTERN: List<Pair<Boolean, Double>> by lazy {
            val dot = 0.15
            val dash = 0.45
            val out = mutableListOf<Pair<Boolean, Double>>()
            fun letter(unit: Double) {
                repeat(3) { i ->
                    out += true to unit
                    out += false to if (i < 2) dot else dash
                }
            }
            letter(dot)
            letter(dash)
            letter(dot)
            out += false to 1.0
            out
        }

        /** 1 周分（約 5 秒）の 16 bit PCM。音の頭と終わりは 5 ms でなめらかにする。 */
        fun buildPattern(): ShortArray {
            val total = PATTERN.sumOf { (it.second * SAMPLE_RATE).toInt() }
            val pcm = ShortArray(total)
            val fade = (0.005 * SAMPLE_RATE).toInt()
            var offset = 0
            for ((on, seconds) in PATTERN) {
                val n = (seconds * SAMPLE_RATE).toInt()
                if (on) {
                    for (i in 0 until n) {
                        val edge = min(i, n - 1 - i)
                        val gain = if (edge < fade) edge.toDouble() / fade else 1.0
                        val v = sin(2 * PI * FREQUENCY * i / SAMPLE_RATE) * gain * 0.9
                        pcm[offset + i] = (v * Short.MAX_VALUE).toInt().toShort()
                    }
                }
                offset += n
            }
            return pcm
        }
    }
}
