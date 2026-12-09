package com.frikolivier.sisumacdroid.companion;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.net.LocalServerSocket;
import android.net.LocalSocketAddress;
import android.net.LocalSocket;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.Process;
import android.util.Log;
import java.io.IOException;
import java.io.OutputStream;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Started by the Mac app with `am start-foreground-service` and stopped with
 * `am stop-service`. Listens on the abstract socket "sisumacdroid-clipboard",
 * which the Mac reaches through adb's `localabstract:` service. Only adbd
 * (the shell uid) may connect, so other apps cannot set the clipboard
 * through it. Clipboard text is never logged.
 */
public final class ClipboardService extends Service {
    static final String SOCKET = "sisumacdroid-clipboard";
    private static final String TAG = "SisuMacDroidClipboard";
    private static final String CHANNEL = "link";
    private static final int SHELL_UID = 2000;

    private volatile LocalServerSocket server;
    private Thread acceptThread;
    private final Handler main = new Handler(Looper.getMainLooper());

    @Override
    public void onCreate() {
        super.onCreate();
        NotificationManager manager = getSystemService(NotificationManager.class);
        manager.createNotificationChannel(new NotificationChannel(CHANNEL, "Mac link", NotificationManager.IMPORTANCE_MIN));
        Notification notification = new Notification.Builder(this, CHANNEL)
            .setContentTitle("SisuMacDroid clipboard")
            .setContentText("Receiving copied text from your Mac")
            .setSmallIcon(android.R.drawable.ic_menu_edit)
            .setOngoing(true)
            .build();
        startForeground(1, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (server == null) {
            try {
                server = new LocalServerSocket(SOCKET);
            } catch (IOException e) {
                Log.e(TAG, "listen failed", e);
                stopSelf();
                return START_NOT_STICKY;
            }
            acceptThread = new Thread(this::acceptLoop, "clipboard-accept");
            acceptThread.start();
        }
        // Not sticky: the Mac starts it again when it needs it.
        return START_NOT_STICKY;
    }

    /**
     * Closing a LocalServerSocket does not wake a blocked accept(), and the
     * name stays bound while it is blocked: the next start then fails with
     * "Address already in use". Wake the accept thread with a connection of
     * our own, let it exit, then close.
     */
    @Override
    public void onDestroy() {
        LocalServerSocket current = server;
        server = null;
        if (current != null) {
            try (LocalSocket wake = new LocalSocket()) {
                wake.connect(new LocalSocketAddress(SOCKET));
            } catch (IOException ignored) {
                // Nothing is accepting; closing below is enough.
            }
            try {
                acceptThread.join(1000);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
            try {
                current.close();
            } catch (IOException ignored) {
                // Best effort; the name is free once the fd closes.
            }
        }
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    private void acceptLoop() {
        while (true) {
            LocalServerSocket current = server;
            if (current == null) return;
            try (LocalSocket socket = current.accept()) {
                if (server == null) return;
                serve(socket);
            } catch (IOException e) {
                if (server == null) return;
            }
        }
    }

    private void serve(LocalSocket socket) throws IOException {
        OutputStream out = socket.getOutputStream();
        int uid = socket.getPeerCredentials().getUid();
        if (uid != SHELL_UID && uid != Process.ROOT_UID) {
            out.write(ClipFrame.reply("not-adb"));
            return;
        }
        socket.setSoTimeout(5000);
        String text;
        try {
            text = ClipFrame.read(socket.getInputStream());
        } catch (ClipFrame.BadFrame bad) {
            out.write(ClipFrame.reply(bad.code));
            return;
        }
        out.write(ClipFrame.reply(setClipboard(text)));
    }

    /** Returns null on success, or an error code. Runs the set on the main thread. */
    private String setClipboard(String text) {
        AtomicReference<String> result = new AtomicReference<>("timeout");
        CountDownLatch done = new CountDownLatch(1);
        main.post(() -> {
            try {
                ClipboardManager clipboard = getSystemService(ClipboardManager.class);
                clipboard.setPrimaryClip(ClipData.newPlainText("From Mac", text));
                result.set(null);
            } catch (RuntimeException e) {
                Log.w(TAG, "clipboard set refused: " + e.getClass().getSimpleName());
                result.set("clipboard-refused");
            }
            done.countDown();
        });
        try {
            done.await(3, TimeUnit.SECONDS);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
        return result.get();
    }
}
