package io.github.pengdingkang.wgstatus;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.app.NotificationManager;
import android.text.TextUtils;
import android.widget.Toast;

public final class StatusReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context context, Intent intent) {
        if (intent == null) return;
        String action = intent.getAction();
        if (Intent.ACTION_MY_PACKAGE_REPLACED.equals(action)) {
            // Android cancels an app's notifications when it is updated. wgksu
            // also re-sends after it installs a new companion, but restoring the
            // cached status here covers updates performed outside wgksu.
            StatusNotifier.repostCached(context, false);
            StatusNotifier.writeActionRequest(context, "resync");
            return;
        }
        if (NotificationManager.ACTION_APP_BLOCK_STATE_CHANGED.equals(action) ||
                NotificationManager.ACTION_NOTIFICATION_CHANNEL_BLOCK_STATE_CHANGED.equals(action)) {
            if (StatusNotifier.canShow(context)) {
                StatusNotifier.repostCached(context, false);
                StatusNotifier.writeActionRequest(context, "resync");
            }
            return;
        }
        if (StatusNotifier.ACTION_CANCEL.equals(action)) {
            StatusNotifier.cancel(context);
            if (isOrderedBroadcast()) setResultCode(StatusNotifier.RESULT_POSTED);
            return;
        }
        if (StatusNotifier.ACTION_UPDATE.equals(action)) {
            String state = intent.getStringExtra("state");
            String iface = intent.getStringExtra("iface");
            String ip4 = intent.getStringExtra("ip4");
            String ip6 = intent.getStringExtra("ip6");
            String mtu = intent.getStringExtra("mtu");
            String dns = intent.getStringExtra("dns");
            String net = intent.getStringExtra("net");
            String blocked = intent.getStringExtra("blocked");
            String toast = intent.getStringExtra("toast");

            boolean actions = !"0".equals(intent.getStringExtra("actions"));
            StatusNotifier.saveState(context, state, iface, ip4, ip6, mtu, dns, net, blocked, actions);
            int result = StatusNotifier.post(context, state, iface, ip4, ip6, mtu, dns, net, blocked, actions);

            // am's default result=0 is also returned when this receiver never
            // ran. ACK only after NotificationManager accepted the post, and
            // report a revoked permission/blocked channel distinctly.
            if (result == StatusNotifier.RESULT_USER_BLOCKED &&
                    !"2".equals(intent.getStringExtra("result_protocol"))) {
                result = StatusNotifier.RESULT_BLOCKED;
            }
            if (result != 0 && isOrderedBroadcast()) setResultCode(result);

            if (!TextUtils.isEmpty(toast)) {
                Toast.makeText(context.getApplicationContext(), toast, Toast.LENGTH_LONG).show();
            }
        }
    }
}
