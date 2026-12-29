package io.github.pengdingkang.wgstatus;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.graphics.Color;
import android.os.Build;
import android.text.TextUtils;

import java.io.File;
import java.io.FileOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.Locale;

public final class StatusNotifier {
    // Channel importance is immutable after creation; bump the ID to change it.
    public static final String CHANNEL_ID = "wgksu_status";
    public static final int NOTIF_ID = 1001;

    /** Ordered-broadcast result: the notification was handed to NotificationManager. */
    public static final int RESULT_POSTED = 7135;
    /** Missing POST_NOTIFICATIONS, also the legacy combined failure code. */
    public static final int RESULT_BLOCKED = 7136;
    /** Disabled channel or app. Do not change the user's settings. */
    public static final int RESULT_USER_BLOCKED = 7137;

    public static final String ACTION_UPDATE = "io.github.pengdingkang.wgstatus.UPDATE";
    public static final String ACTION_CANCEL = "io.github.pengdingkang.wgstatus.CANCEL";
    public static final String ACTION_START = "io.github.pengdingkang.wgstatus.ACTION_START";
    public static final String ACTION_STOP = "io.github.pengdingkang.wgstatus.ACTION_STOP";
    public static final String ACTION_RESUME_AUTO = "io.github.pengdingkang.wgstatus.ACTION_RESUME_AUTO";
    public static final String ACTION_DISMISSED = "io.github.pengdingkang.wgstatus.ACTION_DISMISSED";

    private static final String PREFS = "wgksu_status_cache";

    private StatusNotifier() {}

    public static void writeActionRequest(Context ctx, String token) {
        try {
            File dir = ctx.getFilesDir();
            if (!dir.exists()) {
                dir.mkdirs();
            }
            File tmp = new File(dir, "action.tmp");
            File req = new File(dir, "action.req");
            try (FileOutputStream fos = new FileOutputStream(tmp)) {
                fos.write((token + "\n").getBytes(StandardCharsets.UTF_8));
                fos.getFD().sync();
            }
            if (!tmp.renameTo(req)) {
                try (FileOutputStream fos = new FileOutputStream(req)) {
                    fos.write((token + "\n").getBytes(StandardCharsets.UTF_8));
                }
                tmp.delete();
            }
        } catch (Throwable ignored) {
        }
    }

    public static void saveState(Context ctx, String state, String iface, String ip4, String ip6,
                                 String mtu, String dns, String net, String blocked, boolean actions) {
        SharedPreferences sp = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        sp.edit()
                .putString("state", nonNull(state))
                .putString("iface", nonNull(iface))
                .putString("ip4", nonNull(ip4))
                .putString("ip6", nonNull(ip6))
                .putString("mtu", nonNull(mtu))
                .putString("dns", nonNull(dns))
                .putString("net", nonNull(net))
                .putString("blocked", nonNull(blocked))
                .putString("actions", actions ? "1" : "0")
                .apply();
    }

    public static void cancel(Context ctx) {
        // Forget the cached state as well: a later dismissal callback or package
        // update must never resurrect a notification the user turned off.
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().clear().apply();
        NotificationManager nm = (NotificationManager) ctx.getSystemService(Context.NOTIFICATION_SERVICE);
        if (nm != null) {
            nm.cancel(NOTIF_ID);
        }
    }

    /**
     * Re-post the last status received from wgksu. Used after the app package is
     * replaced (Android cancels its notifications) and when an active tunnel's
     * status is swiped away on Android 14+, where ongoing notifications of a
     * non-foreground-service app are dismissible.
     *
     * @param onlyRunning only re-post when the cached tunnel state is running
     */
    public static boolean repostCached(Context ctx, boolean onlyRunning) {
        SharedPreferences sp = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        String state = sp.getString("state", "");
        if (TextUtils.isEmpty(state)) return false;
        if (onlyRunning && !"running".equals(state)) return false;
        return post(ctx, state,
                sp.getString("iface", "wg0"),
                sp.getString("ip4", ""),
                sp.getString("ip6", ""),
                sp.getString("mtu", ""),
                sp.getString("dns", ""),
                sp.getString("net", ""),
                sp.getString("blocked", ""),
                !"0".equals(sp.getString("actions", "1"))) != 0;
    }

    private static int notificationAccess(Context ctx, NotificationManager nm) {
        try {
            NotificationChannel ch = nm.getNotificationChannel(CHANNEL_ID);
            if (ch != null && ch.getImportance() == NotificationManager.IMPORTANCE_NONE) {
                return RESULT_USER_BLOCKED;
            }
            if (Build.VERSION.SDK_INT >= 33 && ctx.checkSelfPermission(
                    "android.permission.POST_NOTIFICATIONS") != android.content.pm.PackageManager.PERMISSION_GRANTED) {
                // wgksu checks USER_SET / USER_FIXED before attempting a grant.
                return RESULT_BLOCKED;
            }
            return nm.areNotificationsEnabled() ? RESULT_POSTED : RESULT_USER_BLOCKED;
        } catch (RuntimeException unavailable) {
            return 0;
        }
    }

    public static boolean canShow(Context ctx) {
        NotificationManager nm = (NotificationManager) ctx.getSystemService(Context.NOTIFICATION_SERVICE);
        return nm != null && notificationAccess(ctx, nm) == RESULT_POSTED;
    }

    /**
     * Builds and posts the status notification.
     *
     * @return a delivery or access result, or 0 for a transient service failure.
     */
    public static int post(Context ctx, String state, String iface, String ip4, String ip6,
                           String mtu, String dns, String net, String blocked, boolean actions) {
        try {
            File dir = ctx.getFilesDir();
            if (!dir.exists()) dir.mkdirs();
        } catch (Throwable ignored) {
        }
        NotificationManager nm = (NotificationManager) ctx.getSystemService(Context.NOTIFICATION_SERVICE);
        if (nm == null) return 0;

        String lang = Locale.getDefault().getLanguage();
        boolean isZh = "zh".equalsIgnoreCase(lang);
        boolean isRu = "ru".equalsIgnoreCase(lang);

        ensureChannel(nm, isZh, isRu);
        int access = notificationAccess(ctx, nm);
        if (access != RESULT_POSTED) return access;

        boolean running = "running".equals(state);
        boolean starting = "starting".equals(state);
        boolean stopping = "stopping".equals(state);
        boolean manualPaused = "paused".equals(state);
        boolean busy = starting || stopping;
        boolean hasBlocked = !TextUtils.isEmpty(blocked);

        String displayIface = TextUtils.isEmpty(iface) ? "wg0" : iface;
        String subText = displayIface;
        if (running && !TextUtils.isEmpty(mtu)) {
            subText = displayIface + " · MTU " + mtu;
        }

        String title;
        String shortText;
        StringBuilder big = new StringBuilder();

        if (starting) {
            title = isZh ? "正在启动…" : (isRu ? "Запуск…" : "Starting…");
            shortText = displayIface;
        } else if (stopping) {
            title = isZh ? "正在停止…" : (isRu ? "Остановка…" : "Stopping…");
            shortText = displayIface;
        } else if (running) {
            String primaryIp = !TextUtils.isEmpty(ip4) ? ip4 : ip6;
            String connWord = isZh ? "已连接" : (isRu ? "Подключено" : "Connected");
            title = TextUtils.isEmpty(primaryIp) ? connWord : (connWord + " · " + primaryIp);

            StringBuilder summary = new StringBuilder();
            if (!TextUtils.isEmpty(dns)) {
                summary.append("DNS ").append(dns);
            } else if (!TextUtils.isEmpty(ip6) && !ip6.equals(primaryIp)) {
                summary.append(ip6);
            }
            if (!TextUtils.isEmpty(net)) {
                if (summary.length() > 0) summary.append(" · ");
                summary.append(net);
            }
            shortText = summary.length() > 0 ? summary.toString() : displayIface;

            if (!TextUtils.isEmpty(ip4)) {
                big.append("IPv4: ").append(ip4);
            }
            if (!TextUtils.isEmpty(ip6)) {
                if (big.length() > 0) big.append('\n');
                big.append("IPv6: ").append(ip6);
            }
            if (!TextUtils.isEmpty(dns)) {
                if (big.length() > 0) big.append('\n');
                big.append(isZh ? "隧道 DNS：" : (isRu ? "DNS туннеля: " : "Tunnel DNS: ")).append(dns);
            }
            if (!TextUtils.isEmpty(net)) {
                if (big.length() > 0) big.append('\n');
                big.append(isZh ? "当前网络：" : (isRu ? "Сеть: " : "Network: ")).append(net);
            }
        } else if (manualPaused) {
            title = isZh ? "已手动停止" : (isRu ? "Остановлено вручную" : "Manually stopped");
            String pausedNote = isZh ? "自动启停已暂停" : (isRu ? "Авто-туннель на паузе" : "Auto-Tunnel paused");
            shortText = !TextUtils.isEmpty(net) ? (pausedNote + " · " + net) : pausedNote;
            big.append(pausedNote);
            if (hasBlocked) {
                big.append('\n').append(blocked);
            }
            if (!TextUtils.isEmpty(net)) {
                big.append('\n')
                        .append(isZh ? "当前网络：" : (isRu ? "Сеть: " : "Network: "))
                        .append(net);
            }
        } else {
            if (hasBlocked) {
                title = isZh ? "已按自动规则暂停" : (isRu ? "Пауза по авто-правилу" : "Paused by Auto-Tunnel");
                shortText = blocked;
            } else {
                title = isZh ? "已断开" : (isRu ? "Отключено" : "Disconnected");
                shortText = !TextUtils.isEmpty(net)
                        ? net
                        : (isZh ? "使用下方按钮启动或打开控制面板" : (isRu ? "Используйте кнопки ниже для запуска или панели" : "Use the buttons below to start or open the panel"));
            }
            if (hasBlocked && !TextUtils.isEmpty(net)) {
                big.append(blocked).append('\n')
                        .append(isZh ? "当前网络：" : (isRu ? "Сеть: " : "Network: "))
                        .append(net);
            }
        }

        if (!actions) {
            shortText = isZh ? "缺少 inotifyd，通知按钮不可用" : (isRu
                    ? "Кнопки недоступны: нет inotifyd" : "Actions unavailable: inotifyd missing");
            if (big.length() > 0) big.append('\n');
            big.append(shortText);
        }

        // Android 14+ lets users swipe away ongoing notifications of apps
        // without a foreground service. Get a callback so an active tunnel's
        // status can be restored instead of silently disappearing for good.
        Intent dismissIntent = new Intent(ctx, ActionReceiver.class).setAction(ACTION_DISMISSED);
        PendingIntent dismissPi = PendingIntent.getBroadcast(
                ctx, 30, dismissIntent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);

        Notification.Builder builder = new Notification.Builder(ctx, CHANNEL_ID)
                .setSmallIcon(running ? R.drawable.ic_stat_wg : R.drawable.ic_stat_wg_off)
                .setContentTitle(title)
                .setContentText(shortText)
                .setSubText(subText)
                // The notification body is status-only. Only its labelled panel action opens UI.
                .setContentIntent(null)
                .setDeleteIntent(dismissPi)
                // A disconnected/paused status is informational and may be
                // dismissed. Keep the notification pinned only while the
                // tunnel is active or a transition is in progress.
                .setOngoing(running || busy)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setLocalOnly(true)
                .setCategory(Notification.CATEGORY_SERVICE)
                // The lock screen shows the public version only: no addresses,
                // DNS servers, network name or actions.
                .setVisibility(Notification.VISIBILITY_PRIVATE)
                .setPublicVersion(publicVersion(ctx, running, busy, isZh, isRu))
                .setColor(resolveAccentColor(ctx, running));

        if (Build.VERSION.SDK_INT >= 29) {
            builder.setAllowSystemGeneratedContextualActions(false);
        }
        if (Build.VERSION.SDK_INT >= 31) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE);
        }

        if (busy) {
            builder.setProgress(0, 0, true);
        } else if (big.length() > 0) {
            builder.setStyle(new Notification.BigTextStyle().bigText(big.toString()));
        }

        if (actions && !busy) {
            Intent toggleIntent = new Intent(ctx, ActionReceiver.class);
            String toggleLabel;
            int reqCode;
            if (running) {
                toggleIntent.setAction(ACTION_STOP);
                reqCode = 20;
                toggleLabel = isZh ? "停止" : (isRu ? "Остановить" : "Stop");
            } else if (manualPaused && hasBlocked) {
                toggleIntent.setAction(ACTION_RESUME_AUTO);
                reqCode = 22;
                toggleLabel = isZh ? "恢复自动" : (isRu ? "Возобновить авто" : "Resume Auto");
            } else {
                toggleIntent.setAction(ACTION_START);
                reqCode = 21;
                toggleLabel = isZh ? "启动" : (isRu ? "Запустить" : "Start");
            }
            PendingIntent togglePi = PendingIntent.getBroadcast(
                    ctx, reqCode, toggleIntent,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
            builder.addAction(action(toggleLabel, togglePi));
        }

        if (actions) {
            Intent panelIntent = new Intent(ctx, OpenPanelActivity.class);
            panelIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP);
            PendingIntent panelPi = PendingIntent.getActivity(
                    ctx, 10, panelIntent,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
            String panelLabel = isZh ? "控制面板" : (isRu ? "Панель" : "Control Panel");
            builder.addAction(action(panelLabel, panelPi));
        }

        try {
            nm.notify(NOTIF_ID, builder.build());
        } catch (SecurityException revoked) {
            int current = notificationAccess(ctx, nm);
            return current == RESULT_POSTED ? 0 : current;
        } catch (RuntimeException unavailable) {
            return 0;
        }
        return RESULT_POSTED;
    }

    /** Every action needs an unlocked device: anyone could stop the VPN otherwise. */
    private static Notification.Action action(String label, PendingIntent intent) {
        Notification.Action.Builder builder = new Notification.Action.Builder(null, label, intent);
        if (Build.VERSION.SDK_INT >= 31) {
            builder.setAuthenticationRequired(true);
        }
        return builder.build();
    }

    private static Notification publicVersion(Context ctx, boolean running, boolean busy,
                                              boolean isZh, boolean isRu) {
        String text;
        if (busy) {
            text = isZh ? "正在切换…" : (isRu ? "Переключение…" : "Changing…");
        } else if (running) {
            text = isZh ? "已连接" : (isRu ? "Подключено" : "Connected");
        } else {
            text = isZh ? "未连接" : (isRu ? "Не подключено" : "Not connected");
        }
        return new Notification.Builder(ctx, CHANNEL_ID)
                .setSmallIcon(running ? R.drawable.ic_stat_wg : R.drawable.ic_stat_wg_off)
                .setContentTitle("WireGuard")
                .setContentText(text)
                .setShowWhen(false)
                .setColor(resolveAccentColor(ctx, running))
                .build();
    }

    private static void ensureChannel(NotificationManager nm, boolean isZh, boolean isRu) {
        String name = isZh ? "WireGuard 运行状态" : (isRu ? "Статус WireGuard" : "WireGuard Status");
        NotificationChannel current = nm.getNotificationChannel(CHANNEL_ID);
        if (current != null) {
            // Preserve the user's channel settings when the locale changes.
            if (!TextUtils.equals(name, current.getName())) {
                current.setName(name);
                nm.createNotificationChannel(current);
            }
            return;
        }
        // Keep the persistent VPN status quiet; DEFAULT causes the first post
        // after installation to alert on many OEM SystemUI builds.
        NotificationChannel ch = new NotificationChannel(
                CHANNEL_ID, name, NotificationManager.IMPORTANCE_LOW);
        ch.setSound(null, null);
        ch.enableVibration(false);
        ch.enableLights(false);
        ch.setShowBadge(false);
        ch.setLockscreenVisibility(Notification.VISIBILITY_PRIVATE);
        nm.createNotificationChannel(ch);
    }

    private static int resolveAccentColor(Context ctx, boolean running) {
        if (Build.VERSION.SDK_INT >= 31) {
            try {
                return ctx.getColor(running
                        ? android.R.color.system_accent1_600
                        : android.R.color.system_neutral2_500);
            } catch (Throwable ignored) {
            }
        }
        return running ? Color.parseColor("#18181B") : Color.parseColor("#71717A");
    }

    private static String nonNull(String s) {
        return s == null ? "" : s;
    }
}
