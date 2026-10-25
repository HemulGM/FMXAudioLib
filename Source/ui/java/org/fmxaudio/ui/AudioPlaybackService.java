package org.fmxaudio.ui;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ServiceInfo;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.PowerManager;

/** Same-process lifetime anchor for the native Delphi audio workers. */
public final class AudioPlaybackService extends Service {
    static final String CHANNEL = "fmxaudio.playback";
    private static final int NOTIFICATION = 0x464D58;
    private static final String COMMAND = "org.fmxaudio.ui.COMMAND";
    private static final Object LOCK = new Object();
    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    private static volatile AudioOSBridge owner;
    private static volatile AudioPlaybackService instance;
    private static boolean requested;
    private volatile boolean foreground;
    private boolean stopping;
    private AudioOSBridge attached;
    private PowerManager.WakeLock wakeLock;

    static void start(Context context, AudioOSBridge bridge) {
        synchronized (LOCK) {
            if (owner != null && owner != bridge)
                throw new IllegalStateException("Only one FMXAudio integration may own the playback service");
            if (owner == bridge && requested) return;
            // Fail on the caller instead of crashing asynchronously in Service.onCreate.
            try {
                ServiceInfo info = context.getPackageManager().getServiceInfo(
                    new android.content.ComponentName(context, AudioPlaybackService.class), 0);
                if (!context.getPackageName().equals(info.processName))
                    throw new IllegalStateException("FMXAudio service must run in the application process");
                if (Build.VERSION.SDK_INT >= 29
                        && (info.getForegroundServiceType() & ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK) == 0)
                    throw new IllegalStateException("FMXAudio service requires foregroundServiceType=mediaPlayback");
            } catch (PackageManager.NameNotFoundException error) {
                throw new IllegalStateException("AudioPlaybackService is missing from AndroidManifest.xml", error);
            }
            requirePermission(context, "android.permission.WAKE_LOCK");
            if (Build.VERSION.SDK_INT >= 28) requirePermission(context, "android.permission.FOREGROUND_SERVICE");
            if (Build.VERSION.SDK_INT >= 34) requirePermission(context, "android.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK");
            owner = bridge;
            requested = true;
        }
        try {
            Intent intent = new Intent(context, AudioPlaybackService.class);
            if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(intent);
            else context.startService(intent);
        } catch (RuntimeException error) {
            synchronized (LOCK) {
                if (owner == bridge) { owner = null; requested = false; }
            }
            throw error;
        }
    }

    private static void requirePermission(Context context, String permission) {
        if (context.checkCallingOrSelfPermission(permission) != PackageManager.PERMISSION_GRANTED)
            throw new SecurityException("FMXAudio requires " + permission);
    }

    static boolean isForeground(AudioOSBridge bridge) {
        AudioPlaybackService service = instance;
        return owner == bridge && service != null && service.foreground;
    }

    static void stop(Context context, AudioOSBridge bridge) {
        synchronized (LOCK) {
            if (owner != bridge) return;
            owner = null;
            requested = false;
        }
        // A pending startForegroundService must still reach onStartCommand.
        // The main-thread stop checks the current owner to avoid stopping a new session.
        MAIN.post(() -> {
            AudioPlaybackService service = instance;
            if (owner == null && service != null) service.finishPlayback();
        });
    }

    static void refresh(AudioOSBridge bridge) {
        MAIN.post(() -> {
            AudioPlaybackService service = instance;
            if (owner == bridge && service != null && service.foreground) service.updateNotification();
        });
    }

    static PendingIntent command(Context context, int value) {
        Intent intent = new Intent(context, AudioPlaybackService.class)
            .setAction(COMMAND).putExtra("command", value);
        // The service stays foreground while paused. A notification never starts
        // a new native player after the process has died.
        return PendingIntent.getService(context, value, intent,
            PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
    }

    @Override public void onCreate() {
        super.onCreate();
        instance = this;
        if (Build.VERSION.SDK_INT >= 26) {
            NotificationChannel channel = new NotificationChannel(CHANNEL,
                getApplicationInfo().loadLabel(getPackageManager()), NotificationManager.IMPORTANCE_LOW);
            channel.setSound(null, null);
            ((NotificationManager) getSystemService(NOTIFICATION_SERVICE)).createNotificationChannel(channel);
        }
        PowerManager power = (PowerManager) getSystemService(POWER_SERVICE);
        wakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, getPackageName() + ":FMXAudio");
        wakeLock.setReferenceCounted(false);
    }

    @Override public int onStartCommand(Intent intent, int flags, int startId) {
        AudioOSBridge bridge = owner;
        instance = this;
        attached = bridge;
        stopping = false;
        try {
            // Always fulfil the startForegroundService deadline, even if the
            // owner was closed between startForegroundService and this callback.
            Notification notification;
            if (bridge != null) notification = bridge.notification();
            else {
                Notification.Builder builder = Build.VERSION.SDK_INT >= 26
                    ? new Notification.Builder(this, CHANNEL) : new Notification.Builder(this);
                int icon = getResources().getIdentifier("fmxaudio_play", "drawable", getPackageName());
                notification = builder.setSmallIcon(icon).setContentTitle(
                    getApplicationInfo().loadLabel(getPackageManager())).setOngoing(true).build();
            }
            if (Build.VERSION.SDK_INT >= 29)
                startForeground(NOTIFICATION, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK);
            else startForeground(NOTIFICATION, notification);
            foreground = true;
            if (bridge == null) { finishPlayback(); return START_NOT_STICKY; }
            if (intent != null && COMMAND.equals(intent.getAction()))
                bridge.notificationCommand(intent.getIntExtra("command", 0));
            updateWakeLock(bridge);
        } catch (RuntimeException error) {
            if (bridge != null) bridge.serviceFailed(error.toString());
            finishPlayback();
        }
        // A Java service cannot recreate a destroyed Delphi engine/playlist.
        return START_NOT_STICKY;
    }

    private void updateWakeLock(AudioOSBridge bridge) {
        if (bridge.isPlaying()) {
            if (!wakeLock.isHeld()) wakeLock.acquire();
        } else if (wakeLock.isHeld()) wakeLock.release();
    }

    private void updateNotification() {
        AudioOSBridge bridge = owner;
        if (bridge == null) return;
        try {
            ((NotificationManager) getSystemService(NOTIFICATION_SERVICE))
                .notify(NOTIFICATION, bridge.notification());
            updateWakeLock(bridge);
        } catch (RuntimeException error) {
            bridge.serviceFailed(error.toString());
            finishPlayback();
        }
    }

    private void finishPlayback() {
        stopping = true;
        foreground = false;
        if (wakeLock != null && wakeLock.isHeld()) wakeLock.release();
        if (Build.VERSION.SDK_INT >= 24) stopForeground(STOP_FOREGROUND_REMOVE);
        else stopForeground(true);
        stopSelf();
    }

    @Override public void onDestroy() {
        AudioOSBridge bridge = attached;
        if (instance == this) instance = null;
        synchronized (LOCK) { if (owner == bridge) requested = false; }
        if (wakeLock != null && wakeLock.isHeld()) wakeLock.release();
        foreground = false;
        if (!stopping && bridge != null && owner == bridge)
            bridge.serviceFailed("Android stopped the audio playback service");
        super.onDestroy();
    }

    @Override public IBinder onBind(Intent intent) { return null; }
}
