package org.fmxaudio.ui;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.app.Notification;
import android.app.PendingIntent;
import android.media.AudioAttributes;
import android.media.AudioFocusRequest;
import android.media.AudioManager;
import android.media.MediaMetadata;
import android.media.session.MediaSession;
import android.media.session.PlaybackState;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.net.Uri;
import java.io.InputStream;
import java.io.FileInputStream;
import java.io.ByteArrayOutputStream;
import java.util.ArrayDeque;
import java.util.Arrays;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.Future;

/** Platform subclass glue only. No native callbacks, player or third-party SDK. */
public final class AudioOSBridge implements AutoCloseable {
    // Values match TAudioOSCommandKind. Times crossing JNI are milliseconds.
    private static final int PLAY = 1, PAUSE = 2, STOP = 3, NEXT = 4,
        PREVIOUS = 5, SEEK = 6, FOCUS_GAIN = 7, FOCUS_LOSS = 8,
        FOCUS_TRANSIENT = 9, FOCUS_DUCK = 10, NOISY = 11;
    private final Context context;
    private final AudioManager audio;
    private final MediaSession session;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final ArrayDeque<long[]> commands = new ArrayDeque<>();
    private AudioFocusRequest focusRequest;
    private boolean active, closed, receiverRegistered, focusGranted;
    private long actions, lastPosition;
    private int state = PlaybackState.STATE_NONE;
    private String title = "", artist = "", album = "", serviceError = "";
    private String mediaId = "", artworkURI = "";
    private long duration, artworkGeneration;
    private byte[] artworkData;
    private Bitmap artwork;
    private Future<?> artworkTask;
    private final ThreadPoolExecutor artworkLoader = new ThreadPoolExecutor(1, 1, 0,
        TimeUnit.MILLISECONDS, new LinkedBlockingQueue<Runnable>());
    private static final int MAX_ARTWORK_BYTES = 16 * 1024 * 1024;

    private synchronized void enqueue(int kind, long position) {
        if (active && !closed) commands.addLast(new long[] {kind, position});
    }

    private synchronized void transport(int kind, long action, long position) {
        if ((actions & action) != 0) enqueue(kind, position);
    }

    private final AudioManager.OnAudioFocusChangeListener focusListener = this::focusChanged;

    private synchronized void focusChanged(int change) {
        if (closed || !active) return;
        focusGranted = change == AudioManager.AUDIOFOCUS_GAIN;
        switch (change) {
            case AudioManager.AUDIOFOCUS_GAIN: enqueue(FOCUS_GAIN, 0); break;
            case AudioManager.AUDIOFOCUS_LOSS: enqueue(FOCUS_LOSS, 0); break;
            case AudioManager.AUDIOFOCUS_LOSS_TRANSIENT: enqueue(FOCUS_TRANSIENT, 0); break;
            case AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK: enqueue(FOCUS_DUCK, 0); break;
            default: break;
        }
    }

    private final BroadcastReceiver noisyReceiver = new BroadcastReceiver() {
        @Override public void onReceive(Context sender, Intent intent) {
            synchronized (AudioOSBridge.this) {
                if (AudioManager.ACTION_AUDIO_BECOMING_NOISY.equals(intent.getAction())
                        && state == PlaybackState.STATE_PLAYING) enqueue(NOISY, 0);
            }
        }
    };

    public AudioOSBridge(Context owner) {
        context = owner.getApplicationContext();
        audio = (AudioManager) context.getSystemService(Context.AUDIO_SERVICE);
        session = new MediaSession(context, "FMXAudio");
        session.setFlags(MediaSession.FLAG_HANDLES_MEDIA_BUTTONS
            | MediaSession.FLAG_HANDLES_TRANSPORT_CONTROLS);
        session.setCallback(new MediaSession.Callback() {
            @Override public void onPlay() { transport(PLAY, PlaybackState.ACTION_PLAY, 0); }
            @Override public void onPause() { transport(PAUSE, PlaybackState.ACTION_PAUSE, 0); }
            @Override public void onStop() { transport(STOP, PlaybackState.ACTION_STOP, 0); }
            @Override public void onSkipToNext() { transport(NEXT, PlaybackState.ACTION_SKIP_TO_NEXT, 0); }
            @Override public void onSkipToPrevious() { transport(PREVIOUS, PlaybackState.ACTION_SKIP_TO_PREVIOUS, 0); }
            @Override public void onSeekTo(long position) { transport(SEEK, PlaybackState.ACTION_SEEK_TO, Math.max(0, position)); }
            @Override public void onCustomAction(String action, android.os.Bundle extras) {
                if ("org.fmxaudio.ui.STOP".equals(action)) transport(STOP, PlaybackState.ACTION_STOP, 0);
            }
        }, handler);
    }

    public synchronized void setActive(boolean value) {
        if (closed || active == value) return;
        if (value) {
            serviceError = "";
            IntentFilter filter = new IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY);
            if (Build.VERSION.SDK_INT >= 33)
                context.registerReceiver(noisyReceiver, filter, Context.RECEIVER_NOT_EXPORTED);
            else context.registerReceiver(noisyReceiver, filter);
            receiverRegistered = true;
            try {
                session.setActive(true);
                active = true;
            } catch (RuntimeException error) {
                context.unregisterReceiver(noisyReceiver);
                receiverRegistered = false;
                throw error;
            }
        } else {
            active = false;
            AudioPlaybackService.stop(context, this);
            abandonAudioFocus();
            commands.clear();
            if (receiverRegistered) {
                context.unregisterReceiver(noisyReceiver);
                receiverRegistered = false;
            }
            session.setActive(false);
        }
    }

    public synchronized void setMetadata(String id, String title, String artist, String album,
            String artworkURI, long duration) {
        setMetadata(id, title, artist, album, artworkURI, null, duration);
    }

    public synchronized void setMetadata(String id, String title, String artist, String album,
            String uri, byte[] data, long duration) {
        if (closed) return;
        this.mediaId = id;
        this.title = title;
        this.artist = artist;
        this.album = album;
        this.duration = duration;
        if (uri == null) uri = "";
        if (data != null && data.length == 0) data = null;
        if (data != null && data.length > MAX_ARTWORK_BYTES) data = null;
        if (!uri.equals(this.artworkURI) || !Arrays.equals(data, this.artworkData)) {
            this.artworkURI = uri;
            this.artworkData = data == null ? null : data.clone();
            artwork = null; // Never display the preceding track's cover.
            final long generation = ++artworkGeneration;
            if (artworkTask != null) artworkTask.cancel(true);
            artworkLoader.purge();
            final String source = uri;
            final byte[] encoded = this.artworkData;
            if (encoded != null || !source.isEmpty()) artworkTask = artworkLoader.submit(() -> {
                Bitmap decoded = loadArtwork(source, encoded);
                synchronized (AudioOSBridge.this) {
                    if (closed || generation != artworkGeneration) return;
                    artwork = decoded;
                    publishMetadata();
                }
            });
        }
        publishMetadata();
    }

    private void publishMetadata() {
        MediaMetadata.Builder metadata = new MediaMetadata.Builder()
            .putString(MediaMetadata.METADATA_KEY_MEDIA_ID, mediaId)
            .putString(MediaMetadata.METADATA_KEY_TITLE, title)
            .putString(MediaMetadata.METADATA_KEY_ARTIST, artist)
            .putString(MediaMetadata.METADATA_KEY_ALBUM, album)
            .putString(MediaMetadata.METADATA_KEY_ART_URI, artworkURI)
            .putString(MediaMetadata.METADATA_KEY_ALBUM_ART_URI, artworkURI)
            .putLong(MediaMetadata.METADATA_KEY_DURATION, duration > 0 ? duration : -1);
        if (artwork != null) metadata.putBitmap(MediaMetadata.METADATA_KEY_ART, artwork)
            .putBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART, artwork)
            .putBitmap(MediaMetadata.METADATA_KEY_DISPLAY_ICON, artwork);
        session.setMetadata(metadata.build());
        AudioPlaybackService.refresh(this);
    }

    private Bitmap loadArtwork(String source, byte[] encoded) {
        try {
            if (encoded == null) {
                Uri uri = Uri.parse(source);
                String scheme = uri.getScheme();
                // Networking/caching belongs to the host; the bridge reads local covers.
                if (scheme != null && !"content".equals(scheme) && !"file".equals(scheme)) return null;
                try (InputStream input = scheme == null ? new FileInputStream(source)
                        : context.getContentResolver().openInputStream(uri);
                     ByteArrayOutputStream output = new ByteArrayOutputStream()) {
                    if (input == null) return null;
                    byte[] buffer = new byte[8192];
                    int count;
                    while ((count = input.read(buffer)) != -1) {
                        if (Thread.currentThread().isInterrupted()
                                || output.size() + count > MAX_ARTWORK_BYTES) return null;
                        output.write(buffer, 0, count);
                    }
                    encoded = output.toByteArray();
                }
            }
            BitmapFactory.Options options = new BitmapFactory.Options();
            options.inJustDecodeBounds = true;
            BitmapFactory.decodeByteArray(encoded, 0, encoded.length, options);
            if (options.outWidth <= 0 || options.outHeight <= 0) return null;
            options.inSampleSize = 1;
            while (Math.max(options.outWidth, options.outHeight) / options.inSampleSize > 1024)
                options.inSampleSize *= 2;
            options.inJustDecodeBounds = false;
            return BitmapFactory.decodeByteArray(encoded, 0, encoded.length, options);
        } catch (java.io.IOException | RuntimeException error) {
            return null; // An unavailable/invalid cover never interrupts playback.
        }
    }

    public synchronized void setPlayback(int value, long position, long supportedActions) {
        if (closed) return;
        boolean changed = state != value || actions != supportedActions;
        state = value;
        actions = supportedActions;
        long advertised = actions;
        if ((actions & (PlaybackState.ACTION_PLAY | PlaybackState.ACTION_PAUSE))
                == (PlaybackState.ACTION_PLAY | PlaybackState.ACTION_PAUSE))
            advertised |= PlaybackState.ACTION_PLAY_PAUSE;
        PlaybackState.Builder playback = new PlaybackState.Builder().setActions(advertised)
            .setState(state, position, state == PlaybackState.STATE_PLAYING ? 1f : 0f,
                SystemClock.elapsedRealtime());
        // Android 13+ derives media controls from PlaybackState. Expose Stop as
        // a custom slot as well as the pre-13 Notification.Action.
        if ((actions & PlaybackState.ACTION_STOP) != 0)
            playback.addCustomAction("org.fmxaudio.ui.STOP", "Stop", icon("stop"));
        session.setPlaybackState(playback.build());
        if (changed) AudioPlaybackService.refresh(this);
    }

    @SuppressWarnings("deprecation")
    public synchronized boolean requestAudioFocus() {
        if (closed || !active) return false;
        if (!serviceError.isEmpty()) throw new IllegalStateException(serviceError);
        // Starting a service is asynchronous. Never play before onStartCommand
        // has promoted it; this also satisfies Android 15's focus prerequisite.
        AudioPlaybackService.start(context, this);
        if (!AudioPlaybackService.isForeground(this)) return false;
        if (focusGranted) return true;
        int result;
        if (Build.VERSION.SDK_INT >= 26) {
            if (focusRequest == null) focusRequest = new AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(new AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
                .setWillPauseWhenDucked(true)
                .setOnAudioFocusChangeListener(focusListener, handler).build();
            result = audio.requestAudioFocus(focusRequest);
        } else result = audio.requestAudioFocus(focusListener,
            AudioManager.STREAM_MUSIC, AudioManager.AUDIOFOCUS_GAIN);
        focusGranted = result == AudioManager.AUDIOFOCUS_REQUEST_GRANTED;
        return focusGranted;
    }

    @SuppressWarnings("deprecation")
    public synchronized void abandonAudioFocus() {
        focusGranted = false;
        if (Build.VERSION.SDK_INT >= 26) {
            if (focusRequest != null) audio.abandonAudioFocusRequest(focusRequest);
        } else audio.abandonAudioFocus(focusListener);
    }

    public synchronized int pollCommand() {
        long[] command = commands.pollFirst();
        lastPosition = command == null ? 0 : command[1];
        return command == null ? 0 : (int) command[0];
    }

    public synchronized long commandPosition() { return lastPosition; }

    public synchronized String backgroundError() { return serviceError; }

    synchronized void serviceFailed(String error) {
        serviceError = error;
        enqueue(FOCUS_LOSS, 0);
    }

    synchronized boolean isPlaying() {
        return active && !closed && (state == PlaybackState.STATE_PLAYING || state == PlaybackState.STATE_BUFFERING);
    }

    synchronized void notificationCommand(int command) {
        switch (command) {
            case PLAY: transport(PLAY, PlaybackState.ACTION_PLAY, 0); break;
            case PAUSE: transport(PAUSE, PlaybackState.ACTION_PAUSE, 0); break;
            case STOP: transport(STOP, PlaybackState.ACTION_STOP, 0); break;
            case NEXT: transport(NEXT, PlaybackState.ACTION_SKIP_TO_NEXT, 0); break;
            case PREVIOUS: transport(PREVIOUS, PlaybackState.ACTION_SKIP_TO_PREVIOUS, 0); break;
            default: break;
        }
    }

    private int icon(String name) {
        int id = context.getResources().getIdentifier("fmxaudio_" + name, "drawable", context.getPackageName());
        if (id == 0) throw new IllegalStateException("Missing FMXAudio notification drawable: " + name);
        return id;
    }

    synchronized Notification notification() {
        Notification.Builder builder = Build.VERSION.SDK_INT >= 26
            ? new Notification.Builder(context, AudioPlaybackService.CHANNEL)
            : new Notification.Builder(context);
        String label = context.getApplicationInfo().loadLabel(context.getPackageManager()).toString();
        builder.setSmallIcon(icon("play")).setContentTitle(title.isEmpty() ? label : title)
            .setContentText(artist.isEmpty() ? album : artist).setOngoing(true)
            .setOnlyAlertOnce(true).setShowWhen(false).setVisibility(Notification.VISIBILITY_PUBLIC)
            .setCategory(Notification.CATEGORY_TRANSPORT);
        if (artwork != null) builder.setLargeIcon(artwork);
        Intent launch = context.getPackageManager().getLaunchIntentForPackage(context.getPackageName());
        if (launch != null) builder.setContentIntent(PendingIntent.getActivity(context, 0, launch,
            PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE));
        int count = 0, primary = -1;
        if ((actions & PlaybackState.ACTION_SKIP_TO_PREVIOUS) != 0) {
            builder.addAction(icon("previous"), "Previous", AudioPlaybackService.command(context, PREVIOUS));
            count++;
        }
        boolean playing = state == PlaybackState.STATE_PLAYING || state == PlaybackState.STATE_BUFFERING;
        if (playing && (actions & PlaybackState.ACTION_PAUSE) != 0) {
            primary = count++;
            builder.addAction(icon("pause"), "Pause", AudioPlaybackService.command(context, PAUSE));
        } else if (!playing && (actions & PlaybackState.ACTION_PLAY) != 0) {
            primary = count++;
            builder.addAction(icon("play"), "Play", AudioPlaybackService.command(context, PLAY));
        }
        if ((actions & PlaybackState.ACTION_SKIP_TO_NEXT) != 0) {
            builder.addAction(icon("next"), "Next", AudioPlaybackService.command(context, NEXT));
            count++;
        }
        if ((actions & PlaybackState.ACTION_STOP) != 0) {
            builder.addAction(icon("stop"), "Stop", AudioPlaybackService.command(context, STOP));
            count++;
        }
        Notification.MediaStyle style = new Notification.MediaStyle().setMediaSession(session.getSessionToken());
        if (count > 0) {
            int[] compact = new int[Math.min(count, 3)];
            for (int i = 0; i < compact.length; i++) compact[i] = i;
            // Preserve the primary Play/Pause button if action ordering changes.
            if (primary >= compact.length) compact[compact.length - 1] = primary;
            style.setShowActionsInCompactView(compact);
        }
        return builder.setStyle(style).build();
    }

    @Override public synchronized void close() {
        if (closed) return;
        setActive(false);
        closed = true;
        ++artworkGeneration;
        if (artworkTask != null) artworkTask.cancel(true);
        artworkLoader.shutdownNow();
        artwork = null;
        artworkData = null;
        commands.clear();
        session.setCallback(null);
        session.release();
        handler.removeCallbacksAndMessages(null);
    }
}
