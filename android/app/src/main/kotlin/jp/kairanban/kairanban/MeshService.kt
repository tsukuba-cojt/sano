package jp.kairanban.kairanban

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log

/**
 * すれ違い通信を画面を閉じても続けるための connectedDevice 型 Foreground Service。
 *
 * BLE の実体は [jp.kairanban.kairanban.ble.BleEngine] が持つ。このサービスは
 * 「アプリが前景相当で動いている」状態を OS に示すためだけに存在する。
 */
class MeshService : Service() {

    override fun onCreate() {
        super.onCreate()
        isRunning = true
        createChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // 起動猶予（5〜10 秒）内に必ず startForeground を呼ぶ。
        if (!goForeground()) {
            stopSelf()
            return START_NOT_STICKY
        }
        // 再起動後などエンジンが無い経路でも Dart を立ち上げる。
        (application as? KairanApplication)?.ensureEngine()
        return START_STICKY
    }

    override fun onDestroy() {
        isRunning = false
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun goForeground(): Boolean {
        val notification = buildNotification(this)
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            true
        } catch (e: SecurityException) {
            // API 34+: Bluetooth 権限が無いと connectedDevice 型は開始できない。
            Log.w(TAG, "startForeground に失敗（権限不足）", e)
            false
        } catch (e: IllegalStateException) {
            // ForegroundServiceStartNotAllowedException など（背景からの開始制限）。
            Log.w(TAG, "startForeground に失敗（開始制限）", e)
            false
        }
    }

    private fun createChannel() {
        // 通知チャネルは Android 8.0 から。7.x は通知ごとの優先度で扱う。
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NotificationManager::class.java) ?: return
        val channel = NotificationChannel(
            CHANNEL_ID,
            getString(R.string.mesh_channel_name),
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = getString(R.string.mesh_channel_description)
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }

    companion object {
        private const val TAG = "MeshService"
        private const val CHANNEL_ID = "mesh"
        private const val NOTIFICATION_ID = 1

        /** サービスが生きているか（onCreate〜onDestroy）。 */
        @Volatile
        var isRunning: Boolean = false
            private set

        /** 通知欄に出す「最新: 【避難】…（午後3時10分）」。null なら既定の文。 */
        @Volatile
        private var latestNotice: String? = null

        /**
         * 最後に届いたお知らせを常駐通知の本文に出す（null で既定の文に戻す）。
         * サービスが動いていなければ覚えておき、次に開始したときに出す。
         */
        fun setLatestNotice(context: Context, text: String?) {
            latestNotice = text?.trim()?.takeIf { it.isNotEmpty() }
            if (!isRunning) return
            val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                ?: return
            try {
                manager.notify(NOTIFICATION_ID, buildNotification(context))
            } catch (e: SecurityException) {
                Log.w(TAG, "常駐通知を更新できません", e)
            }
        }

        private fun buildNotification(context: Context): Notification {
            val openApp = PendingIntent.getActivity(
                context,
                0,
                Intent(context, MainActivity::class.java),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(context, CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(context).setPriority(Notification.PRIORITY_LOW)
            }
            val latest = latestNotice
            val text = latest ?: context.getString(R.string.mesh_notification_text)
            builder
                .setContentTitle(context.getString(R.string.mesh_notification_title))
                .setContentText(text)
                .setStyle(Notification.BigTextStyle().bigText(text))
                .setSmallIcon(R.drawable.ic_stat_kairanban)
                .setContentIntent(openApp)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setCategory(Notification.CATEGORY_SERVICE)
                .setVisibility(Notification.VISIBILITY_PUBLIC)
            if (latest != null) {
                // 「交換中」であることは小さな補足に回す。
                builder.setSubText(context.getString(R.string.mesh_notification_text))
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
            }
            return builder.build()
        }

        /** 前景サービスとして開始する。既に動いていれば通知を更新するだけ。 */
        fun start(context: Context) {
            val intent = Intent(context, MeshService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, MeshService::class.java))
        }
    }
}
