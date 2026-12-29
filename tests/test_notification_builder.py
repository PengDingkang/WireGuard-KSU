#!/usr/bin/env python3
"""Execute the real notifier with JVM Android doubles to inspect its published contract.

This validates body/action separation, not Android's UI launch or the manager WebUI itself.
"""
from pathlib import Path
import subprocess
import tempfile
import textwrap

ROOT = Path(__file__).resolve().parents[1]
SOURCES = {
    "android/content/pm/PackageManager.java": "package android.content.pm; public class PackageManager { public static final int PERMISSION_GRANTED=0; }",
    "android/content/Context.java": """
        package android.content;
        public class Context {
            public static final String NOTIFICATION_SERVICE = "notification";
            public static final int MODE_PRIVATE = 0;
            public final android.app.NotificationManager manager = new android.app.NotificationManager();
            public Object getSystemService(String name) { return manager; }
            public Context getApplicationContext() { return this; }
            public java.io.File getFilesDir() { return new java.io.File(System.getProperty("java.io.tmpdir")); }
            public int permission=0;
            public int checkSelfPermission(String name) { return permission; }
            public int getColor(int id) { return id; }
            public SharedPreferences getSharedPreferences(String name, int mode) { return new SharedPreferences(); }
        }
    """,
    "android/content/Intent.java": """
        package android.content;
        public class Intent {
            public static final String ACTION_MY_PACKAGE_REPLACED = "android.intent.action.MY_PACKAGE_REPLACED";
            public static final int FLAG_ACTIVITY_NEW_TASK = 0x10000000, FLAG_ACTIVITY_CLEAR_TOP = 0x04000000;
            public final Class<?> target; public String action; public int flags;
            public Intent(Context context, Class<?> cls) { target = cls; }
            public Intent setAction(String value) { action = value; return this; }
            public String getAction() { return action; }
            public String protocol;
            public String getStringExtra(String key) { return "result_protocol".equals(key) ? protocol : null; }
            public Intent addFlags(int value) { flags |= value; return this; }
        }
    """,
    "android/content/SharedPreferences.java": """
        package android.content;
        public class SharedPreferences {
            public String getString(String key, String fallback) { return fallback; }
            public Editor edit() { return new Editor(); }
            public static class Editor {
                public Editor putString(String key, String value) { return this; }
                public Editor clear() { return this; }
                public void apply() {}
            }
        }
    """,
    "android/app/PendingIntent.java": """
        package android.app;
        import android.content.*;
        public class PendingIntent {
            public static final int FLAG_UPDATE_CURRENT=0x08000000, FLAG_IMMUTABLE=0x04000000;
            public final boolean activity; public final Intent intent; public final int flags;
            private PendingIntent(boolean kind, Intent target, int value) { activity=kind; intent=target; flags=value; }
            public static PendingIntent getActivity(Context c,int request,Intent intent,int flags) { return new PendingIntent(true,intent,flags); }
            public static PendingIntent getBroadcast(Context c,int request,Intent intent,int flags) { return new PendingIntent(false,intent,flags); }
        }
    """,
    "android/app/Notification.java": """
        package android.app;
        import android.content.Context;
        public class Notification {
            public static final String CATEGORY_SERVICE="service";
            public static final int VISIBILITY_PUBLIC=1, VISIBILITY_PRIVATE=0, FOREGROUND_SERVICE_IMMEDIATE=1;
            public PendingIntent contentIntent, deleteIntent;
            public boolean ongoing;
            public String channelId, title="", text="", sub="", big="";
            public int visibility=99;
            public Notification publicVersion;
            public final java.util.List<Action> actions = new java.util.ArrayList<>();
            public static class Action {
                public String title; public PendingIntent intent; public boolean authenticated;
                public static class Builder {
                    final Action value = new Action();
                    public Builder(Object icon, String title, PendingIntent intent) { value.title=title; value.intent=intent; }
                    public Builder setAuthenticationRequired(boolean x) { value.authenticated=x; return this; }
                    public Action build() { return value; }
                }
            }
            public static class BigTextStyle { String value; public BigTextStyle bigText(String text) { value=text; return this; } }
            public static class Builder {
                final Notification value = new Notification();
                public Builder(Context c,String channel) { value.channelId=channel; }
                public Builder setContentIntent(PendingIntent intent) { value.contentIntent=intent; return this; }
                public Builder setDeleteIntent(PendingIntent intent) { value.deleteIntent=intent; return this; }
                public Builder addAction(Action action) { value.actions.add(action); return this; }
                public Builder setSmallIcon(int x) { return this; }
                public Builder setContentTitle(String x) { value.title=x; return this; }
                public Builder setContentText(String x) { value.text=x; return this; }
                public Builder setSubText(String x) { value.sub=x; return this; }
                public Builder setOngoing(boolean x) { value.ongoing=x; return this; }
                public Builder setOnlyAlertOnce(boolean x) { return this; }
                public Builder setShowWhen(boolean x) { return this; }
                public Builder setLocalOnly(boolean x) { return this; }
                public Builder setCategory(String x) { return this; }
                public Builder setVisibility(int x) { value.visibility=x; return this; }
                public Builder setPublicVersion(Notification x) { value.publicVersion=x; return this; }
                public Builder setColor(int x) { return this; }
                public Builder setAllowSystemGeneratedContextualActions(boolean x) { return this; }
                public Builder setForegroundServiceBehavior(int x) { return this; }
                public Builder setProgress(int x,int y,boolean z) { return this; }
                public Builder setStyle(BigTextStyle style) { value.big=style.value; return this; }
                public Notification build() { return value; }
            }
        }
    """,
    "android/app/NotificationManager.java": """
        package android.app;
        public class NotificationManager {
            public static final String ACTION_APP_BLOCK_STATE_CHANGED="android.app.action.APP_BLOCK_STATE_CHANGED";
            public static final String ACTION_NOTIFICATION_CHANNEL_BLOCK_STATE_CHANGED="android.app.action.NOTIFICATION_CHANNEL_BLOCK_STATE_CHANGED";
            public static final int IMPORTANCE_DEFAULT=3, IMPORTANCE_LOW=2, IMPORTANCE_NONE=0;
            public Notification last;
            public NotificationChannel lastChannel;
            public boolean enabled=true;
            public final java.util.Set<String> deleted=new java.util.HashSet<>();
            public int creates, deletes;
            public void createNotificationChannel(NotificationChannel channel) { creates++; lastChannel=channel; }
            public void deleteNotificationChannel(String id) { deletes++; deleted.add(id); }
            public NotificationChannel getNotificationChannel(String id) {
                return lastChannel!=null && lastChannel.id.equals(id) ? lastChannel : null;
            }
            public boolean areNotificationsEnabled() { return enabled; }
            public void notify(int id,Notification notification) { last=notification; }
            public void cancel(int id) { last=null; }
        }
    """,
    "android/app/NotificationChannel.java": """
        package android.app;
        public class NotificationChannel {
            public static final int IMPORTANCE_DEFAULT=3, IMPORTANCE_LOW=2;
            public final String id; public final int importance; private CharSequence name;
            public NotificationChannel(String id,String name,int importance) { this.id=id; this.name=name; this.importance=importance; }
            public CharSequence getName() { return name; }
            public void setName(CharSequence name) { this.name=name; }
            public int getImportance() { return importance; }
            public int lockscreen=99;
            public void setSound(Object value,Object attrs) {}
            public void enableVibration(boolean value) {}
            public void enableLights(boolean value) {}
            public void setShowBadge(boolean value) {}
            public void setLockscreenVisibility(int value) { lockscreen=value; }
        }
    """,
    "android/os/Build.java": "package android.os; public class Build { public static class VERSION { public static int SDK_INT=35; } }",
    "android/graphics/Color.java": "package android.graphics; public class Color { public static int parseColor(String value) { return 0; } }",
    "android/text/TextUtils.java": "package android.text; public class TextUtils { public static boolean equals(CharSequence a,CharSequence b) { return java.util.Objects.equals(a,b); } public static boolean isEmpty(String value) { return value==null || value.isEmpty(); } }",
    "android/content/BroadcastReceiver.java": "package android.content; public abstract class BroadcastReceiver { public abstract void onReceive(Context context, Intent intent); public boolean isOrderedBroadcast() { return true; } public int result; public void setResultCode(int code) { result=code; } }",
    "android/widget/Toast.java": "package android.widget; import android.content.Context; public class Toast { public static final int LENGTH_LONG=1; public static Toast makeText(Context c,String text,int duration) { return new Toast(); } public void show() {} }",
    "android/R.java": "package android; public class R { public static class color { public static final int system_accent1_600=1,system_neutral2_500=2; } }",
    "io/github/pengdingkang/wgstatus/R.java": "package io.github.pengdingkang.wgstatus; public class R { public static class drawable { public static final int ic_stat_wg=1,ic_stat_wg_off=2; } }",
    "io/github/pengdingkang/wgstatus/OpenPanelActivity.java": "package io.github.pengdingkang.wgstatus; public class OpenPanelActivity {}",
    "NotificationContract.java": """
        import android.app.*;
        import android.content.*;
        import io.github.pengdingkang.wgstatus.*;
        import java.util.Locale;
        public class NotificationContract {
            public static void main(String[] args) throws Exception {
                int cases=0;
                for (int sdk : new int[]{28,31,35}) for (String lang : new String[]{"zh","en","ru"})
                    for (String state : new String[]{"running","stopped","starting","stopping","paused"})
                        for (String blocked : new String[]{"","Blocked by rule"}) {
                            android.os.Build.VERSION.SDK_INT=sdk;
                            Locale.setDefault(new Locale(lang));
                            Context context=new Context();
                            int result=StatusNotifier.post(context,state,"wg0","10.0.0.2","fd00::2","1420","10.0.0.1","Wi-Fi Home_5G",blocked,true);
                            Notification n=context.manager.last;
                            if(result!=StatusNotifier.RESULT_POSTED) throw new AssertionError("Posted status must be acknowledged: "+state);
                            if(n.deleteIntent==null || n.deleteIntent.activity || n.deleteIntent.intent.target!=ActionReceiver.class ||
                                    !StatusNotifier.ACTION_DISMISSED.equals(n.deleteIntent.intent.action) ||
                                    (n.deleteIntent.flags & PendingIntent.FLAG_IMMUTABLE)==0)
                                throw new AssertionError("Dismissal must notify the immutable ActionReceiver callback: "+state);
                            if(n==null || n.contentIntent!=null) throw new AssertionError("Status body must have no click operation: "+state);
                            NotificationChannel channel=context.manager.lastChannel;
                            if(channel==null || !channel.id.equals(n.channelId) || channel.importance!=NotificationManager.IMPORTANCE_LOW ||
                                    channel.lockscreen!=Notification.VISIBILITY_PRIVATE)
                                throw new AssertionError("Status channel must be visible, and private on the lock screen");
                            // A locked phone may show that a VPN exists, not its addresses or the network name.
                            Notification shown=n.publicVersion;
                            if(n.visibility!=Notification.VISIBILITY_PRIVATE || shown==null) throw new AssertionError("Lock screen shows the full status: "+state);
                            String visible=shown.title+shown.text+shown.sub+shown.big;
                            for(String secret : new String[]{"10.0.0","fd00","Home_5G","wg0","1420","Blocked"})
                                if(visible.contains(secret)) throw new AssertionError("Lock screen shows "+secret);
                            if(shown.text.isEmpty() || !shown.actions.isEmpty()) throw new AssertionError("Bad lock screen version: "+state);
                            boolean running="running".equals(state), busy="starting".equals(state)||"stopping".equals(state);
                            if(n.ongoing != (running || busy)) throw new AssertionError("Only active/transition notifications should be pinned: "+state);
                            int panels=0;
                            for (Notification.Action action : n.actions) {
                                if(action.authenticated != (sdk>=31)) throw new AssertionError("Action works on a locked phone: "+action.title);
                                PendingIntent pi=action.intent;
                                if(pi.activity) {
                                    panels++;
                                    if(pi.intent.target!=OpenPanelActivity.class) throw new AssertionError("Wrong panel launch target");
                                    if((pi.flags & PendingIntent.FLAG_IMMUTABLE)==0) throw new AssertionError("Mutable panel operation");
                                    String label="zh".equals(lang)?"控制面板":"ru".equals(lang)?"Панель":"Control Panel";
                                    if(!label.equals(action.title)) throw new AssertionError("Unlabelled panel operation");
                                } else if(pi.intent.target!=ActionReceiver.class) throw new AssertionError("Unexpected non-panel action");
                            }
                            if(panels!=1) throw new AssertionError("Exactly one panel action must remain: "+state);
                            if(n.actions.size()!=(busy?1:2)) throw new AssertionError("Toggle availability changed: "+state);
                            cases++;
                        }
                Context renamed=new Context();
                NotificationChannel original=new NotificationChannel(StatusNotifier.CHANNEL_ID,"Old name",NotificationManager.IMPORTANCE_NONE);
                renamed.manager.lastChannel=original;
                int updates=0;
                for(String language : new String[]{"en","zh","ru"}) {
                    Locale.setDefault(Locale.forLanguageTag(language));
                    String name="en".equals(language)?"WireGuard Status":"zh".equals(language)?"WireGuard 运行状态":"Статус WireGuard";
                    updates++;
                    for(int repeat=0;repeat<2;repeat++) {
                        int result=StatusNotifier.post(renamed,"running","wg0","","","","","","",true);
                        if(renamed.manager.creates!=updates || renamed.manager.deletes!=0 ||
                                renamed.manager.lastChannel!=original || !name.equals(original.getName()) ||
                                result!=StatusNotifier.RESULT_USER_BLOCKED)
                            throw new AssertionError("Unexpected channel update for "+language);
                    }
                }
                Context blockedContext=new Context();
                blockedContext.manager.enabled=false;
                blockedContext.permission=-1;
                if(StatusNotifier.post(blockedContext,"running","wg0","10.0.0.2","","1420","","","",true)!=StatusNotifier.RESULT_BLOCKED)
                    throw new AssertionError("Revoked notification permission must be reported to wgksu");

                StatusReceiver receiver=new StatusReceiver();
                Intent update=new Intent(blockedContext,StatusReceiver.class).setAction(StatusNotifier.ACTION_UPDATE);
                blockedContext.permission=0;
                receiver.onReceive(blockedContext,update);
                if(receiver.result!=7136) throw new AssertionError("Legacy shell needs combined blocked code");
                update.protocol="2";
                receiver.onReceive(blockedContext,update);
                if(receiver.result!=7137) throw new AssertionError("App block was treated as revocation");
                blockedContext.manager.enabled=true;
                blockedContext.manager.lastChannel=new NotificationChannel(StatusNotifier.CHANNEL_ID,"status",0);
                receiver.onReceive(blockedContext,update);
                if(receiver.result!=7137) throw new AssertionError("Channel block was treated as revocation");
                Context lifecycle=new Context();
                java.io.File actionFile=new java.io.File(lifecycle.getFilesDir(),"action.req");
                StatusNotifier.post(lifecycle,"running","wg0","","","","","","",false);
                if(!lifecycle.manager.last.actions.isEmpty() || !lifecycle.manager.last.text.contains("inotifyd"))
                    throw new AssertionError("Missing listener left dead actions on the notification");
                StatusNotifier.post(lifecycle,"running","wg0","","","","","","",true);
                Notification confirmed=lifecycle.manager.last;
                ActionReceiver actions=new ActionReceiver();
                for (String action : new String[]{StatusNotifier.ACTION_START, StatusNotifier.ACTION_STOP}) {
                    actions.onReceive(lifecycle,new Intent(lifecycle,ActionReceiver.class).setAction(action));
                    if(lifecycle.manager.last != confirmed || !actionFile.isFile())
                        throw new AssertionError("Unconfirmed tap replaced the status with a transition");
                }
                receiver.onReceive(lifecycle,new Intent(lifecycle,StatusReceiver.class).setAction(StatusNotifier.ACTION_CANCEL));
                if(lifecycle.manager.last!=null) throw new AssertionError("Cancel did not clear the notification");
                actionFile.delete();
                receiver.onReceive(lifecycle,new Intent(lifecycle,StatusReceiver.class).setAction(Intent.ACTION_MY_PACKAGE_REPLACED));
                if(!actionFile.isFile() || !new String(java.nio.file.Files.readAllBytes(actionFile.toPath()),java.nio.charset.StandardCharsets.UTF_8).startsWith("resync\\n"))
                    throw new AssertionError("Package replacement did not enqueue a status resync");
                actionFile.delete();
                receiver.onReceive(lifecycle,new Intent(lifecycle,StatusReceiver.class).setAction(NotificationManager.ACTION_APP_BLOCK_STATE_CHANGED));
                if(!actionFile.isFile() || !new String(java.nio.file.Files.readAllBytes(actionFile.toPath()),java.nio.charset.StandardCharsets.UTF_8).startsWith("resync\\n"))
                    throw new AssertionError("Unblocked app did not enqueue a status resync");
                actionFile.delete();
                lifecycle.manager.enabled=false;
                receiver.onReceive(lifecycle,new Intent(lifecycle,StatusReceiver.class).setAction(NotificationManager.ACTION_NOTIFICATION_CHANNEL_BLOCK_STATE_CHANGED));
                if(actionFile.exists()) throw new AssertionError("Blocked channel incorrectly enqueued an unblocking resync");
                System.out.println("Notification body/action contract passed: "+cases+" cases");
            }
        }
    """,
}

manifest = (ROOT / "companion/AndroidManifest.xml").read_text(encoding="utf-8")
for action in (
    "android.app.action.APP_BLOCK_STATE_CHANGED",
    "android.app.action.NOTIFICATION_CHANNEL_BLOCK_STATE_CHANGED",
):
    if action not in manifest:
        raise AssertionError(f"Missing system receiver registration: {action}")

with tempfile.TemporaryDirectory(prefix="wgksu-notification-contract-") as tmp:
    root = Path(tmp)
    java = []
    for name, source in SOURCES.items():
        file = root / name
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(textwrap.dedent(source), encoding="utf-8")
        java.append(str(file))
    java.append(str(ROOT / "companion/src/io/github/pengdingkang/wgstatus/StatusNotifier.java"))
    java.append(str(ROOT / "companion/src/io/github/pengdingkang/wgstatus/StatusReceiver.java"))
    java.append(str(ROOT / "companion/src/io/github/pengdingkang/wgstatus/ActionReceiver.java"))
    subprocess.run(["javac", "-encoding", "UTF-8", "-d", str(root / "classes"), *java], check=True)
    subprocess.run(["java", f"-Djava.io.tmpdir={root}", "-cp", str(root / "classes"), "NotificationContract"], check=True)
