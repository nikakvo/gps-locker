package io.github.nikakvo.gpslocker;

import android.Manifest;
import android.annotation.SuppressLint;
import android.app.AppOpsManager;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.content.pm.ServiceInfo;
import android.graphics.drawable.Icon;
import android.location.GnssStatus;
import android.location.Location;
import android.location.LocationListener;
import android.location.LocationManager;
import android.location.LocationRequest;
import android.net.Uri;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.IBinder;
import android.os.Process;
import android.os.SystemClock;
import android.provider.Settings;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.FileDescriptor;
import java.io.PrintWriter;
import java.util.HashSet;
import java.util.Locale;
import java.util.Set;
import java.util.concurrent.Executor;

/**
 * Keeps the GNSS engine running with a permanent 1 Hz high-accuracy GPS request,
 * so the chip never drops its satellites while navigation apps come and go.
 *
 * Control (root shell), always through the foreground trampoline:
 *   am start -n io.github.nikakvo.gpslocker/.ToggleActivity -a io.github.nikakvo.gpslocker.START
 *   am start -n io.github.nikakvo.gpslocker/.ToggleActivity -a io.github.nikakvo.gpslocker.STOP
 * Status as JSON (root shell):
 *   dumpsys activity service io.github.nikakvo.gpslocker/.LockService
 */
public final class LockService extends Service {

    static final String TAG = "GPSLocker";
    static final String ACTION_START = "io.github.nikakvo.gpslocker.START";
    static final String ACTION_STOP = "io.github.nikakvo.gpslocker.STOP";

    private static final String CHANNEL_ID = "gps_lock";
    private static final int NOTIF_ID = 1;
    /** "The lock could not start", stays after the service is gone. */
    private static final int NOTIF_ERROR_ID = 2;
    private static final long INTERVAL_MS = 1000L;
    private static final long FIX_STALE_MS = 5000L;
    /** Lets the system finish its own work after a location switch, and merges its two broadcasts. */
    private static final long SWITCH_SETTLE_MS = 500L;
    /** No sign of life from the receiver for this long: ask for it again. Doubles up to the maximum. */
    private static final long SILENCE_MIN_MS = 5000L;
    /** The same for a receiver that did answer before. */
    private static final long SILENCE_ALIVE_MS = 15000L;
    private static final long SILENCE_MAX_MS = 120000L;
    private static final long WATCH_MS = 5000L;
    /** Silent for this long and the app op is closed: say that location is blocked. */
    private static final long BLOCKED_AFTER_MS = 2000L;
    /** The satellites of a first fix follow about 1 s after it. A chip that never names them gets this long. */
    private static final long FIRST_FIX_GRACE_MS = 3000L;

    /** Constellation short names, indexed by GnssStatus.CONSTELLATION_* */
    private static final String[] CONST_NAMES = {"UNK", "GPS", "SBAS", "GLO", "QZSS", "BDS", "GAL", "NavIC"};

    /** Shared with the Quick Settings tile (same process). */
    static volatile boolean sRunning;
    static volatile int sUsed;
    static volatile int sVisible;
    static volatile int sL5;
    static volatile boolean sGpsOn = true;
    static volatile boolean sBlocked;
    /** Set by ToggleActivity: run on the main thread once startForeground() was attempted. */
    static Runnable sStartWaiter;

    private LocationManager lm;
    private NotificationManager nm;
    private HandlerThread thread;
    private Handler handler;
    private Executor executor;

    private volatile boolean locking;
    private boolean destroyed;
    private boolean receiverRegistered;
    /** Was the GPS on when we last looked? A request made while it is off never comes alive. */
    private boolean gpsWasOn;
    private long lastSignOfLife;
    private long silenceMs = SILENCE_MIN_MS;
    private boolean answered;
    private boolean silentBefore;
    /** HyperOS can close the location app op while the permission itself stays granted. */
    private volatile boolean blocked;
    /** Last answer of the receiver, or the moment from which one could be expected. */
    private long lastAnswer;
    /** Has the receiver itself fixed a position in this search? */
    private boolean gotFix;
    /** What the engine said about its first fix, and when. Shown together with the position. */
    private long engineTtffMs = -1;
    private long engineFixAt;
    private volatile Location lastFix;
    private volatile long lastFixElapsed;
    private volatile GnssStatus lastStatus;
    private volatile long startedElapsed;
    /** Start of the current search: the lock itself, or location coming back. */
    private volatile long searchElapsed;
    private volatile long ttffMs = -1;
    private long lastPublish;
    private int lastTileUsed = -1;
    private boolean lastTileLocked;
    private boolean lastTileGpsOn = true;

    private final LocationListener locationListener = new LocationListener() {
        @Override
        public void onLocationChanged(Location loc) {
            // The system can hand out an older position before any satellite is heard
            long now = SystemClock.elapsedRealtime();
            boolean first = !gotFix;
            if (first && !satellitesInFix(lastStatus)
                    && (engineTtffMs < 0 || now - engineFixAt < FIRST_FIX_GRACE_MS)) return;
            gotFix = true;
            lastFixElapsed = now;
            lastFix = loc;
            alive();
            // Engine-reported time to first fix is more precise than our own clock
            if (ttffMs < 0) ttffMs = engineTtffMs >= 0 ? engineTtffMs : now - searchElapsed;
            // At once, so the satellite count and the position appear together
            publish(first);
        }

        @Override
        public void onProviderEnabled(String provider) {
            locationSwitched();
        }

        @Override
        public void onProviderDisabled(String provider) {
            locationSwitched();
        }
    };

    private final GnssStatus.Callback gnssCallback = new GnssStatus.Callback() {
        @Override
        public void onSatelliteStatusChanged(GnssStatus status) {
            lastStatus = status;
            alive();
            publish(false);
        }

        @Override
        public void onFirstFix(int ttffMillis) {
            engineTtffMs = ttffMillis;
            engineFixAt = SystemClock.elapsedRealtime();
            if (gotFix) ttffMs = ttffMillis;
        }
    };

    /** Location switched on or off (MODE_CHANGED and PROVIDERS_CHANGED). Runs on the GPS thread. */
    private final BroadcastReceiver locationSwitch = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            locationSwitched();
        }
    };

    private final Runnable checkSwitch = this::checkLocation;
    private final Runnable watch = new Runnable() {
        @Override
        public void run() {
            checkLocation();
            handler.postDelayed(this, WATCH_MS);
        }
    };

    @Override
    public void onCreate() {
        super.onCreate();
        lm = getSystemService(LocationManager.class);
        nm = getSystemService(NotificationManager.class);

        NotificationChannel ch = new NotificationChannel(
                CHANNEL_ID, "GPS lock", NotificationManager.IMPORTANCE_LOW);
        ch.setDescription("Shows the satellite lock while GPS Locker is active");
        ch.setShowBadge(false);
        nm.createNotificationChannel(ch);

        thread = new HandlerThread("gps-locker");
        thread.start();
        handler = new Handler(thread.getLooper());
        executor = handler::post;
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        String action = intent != null ? intent.getAction() : ACTION_START;

        if (ACTION_STOP.equals(action)) {
            shutdown();
            return START_NOT_STICKY;
        }

        try {
            Notification n = buildNotification("Starting GPS lock", "Waiting for satellites");
            if (Build.VERSION.SDK_INT >= 34) {
                startForeground(NOTIF_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);
            } else {
                startForeground(NOTIF_ID, n);
            }
        } catch (RuntimeException e) {
            Log.e(TAG, "startForeground failed", e);
            releaseWaiter();
            refreshTile();
            stopSelf();
            return START_NOT_STICKY;
        }
        releaseWaiter();

        handler.post(this::startLocking);
        return START_STICKY;
    }

    /** Lets the trampoline activity close now that the foreground decision is made. */
    private static void releaseWaiter() {
        Runnable r = sStartWaiter;
        sStartWaiter = null;
        if (r != null) r.run();
    }

    private synchronized void startLocking() {
        if (destroyed) return;
        if (locking) {
            publish(true);
            return;
        }
        if (checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION)
                != PackageManager.PERMISSION_GRANTED) {
            fail("Location permission missing", "Tap to open the settings and allow Location all the time");
            return;
        }

        startedElapsed = SystemClock.elapsedRealtime();
        clearLive();
        gpsWasOn = gpsEnabled();
        blocked = false;
        sBlocked = false;
        lastAnswer = startedElapsed;
        silenceMs = SILENCE_MIN_MS;
        try {
            requestGps();
        } catch (RuntimeException e) {
            Log.e(TAG, "GPS request failed", e);
            releaseGps();
            fail("GPS request failed", String.valueOf(e.getMessage()));
            return;
        }

        IntentFilter f = new IntentFilter(LocationManager.MODE_CHANGED_ACTION);
        f.addAction(LocationManager.PROVIDERS_CHANGED_ACTION);
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(locationSwitch, f, null, handler, Context.RECEIVER_NOT_EXPORTED);
        } else {
            registerReceiver(locationSwitch, f, null, handler);
        }
        receiverRegistered = true;
        handler.postDelayed(watch, WATCH_MS);
        handler.postDelayed(checkSwitch, BLOCKED_AFTER_MS);

        locking = true;
        sRunning = true;
        nm.cancel(NOTIF_ERROR_ID);
        Log.i(TAG, "GPS lock started");
        publish(true);
    }

    @SuppressLint("MissingPermission")
    private void requestGps() {
        LocationRequest req = new LocationRequest.Builder(INTERVAL_MS)
                .setQuality(LocationRequest.QUALITY_HIGH_ACCURACY)
                .setMinUpdateIntervalMillis(INTERVAL_MS)
                .build();
        searchElapsed = SystemClock.elapsedRealtime();
        lastSignOfLife = searchElapsed;
        answered = false;
        silentBefore = false;
        lm.requestLocationUpdates(LocationManager.GPS_PROVIDER, req, executor, locationListener);
        lm.registerGnssStatusCallback(executor, gnssCallback);
    }

    private void releaseGps() {
        try {
            lm.removeUpdates(locationListener);
            lm.unregisterGnssStatusCallback(gnssCallback);
        } catch (RuntimeException e) {
            Log.w(TAG, "GPS release failed", e);
        }
    }

    private boolean gpsEnabled() {
        return lm.isProviderEnabled(LocationManager.GPS_PROVIDER);
    }

    private void locationSwitched() {
        handler.removeCallbacks(checkSwitch);
        handler.postDelayed(checkSwitch, SWITCH_SETTLE_MS);
    }

    /**
     * Android registers a request made while location is off as "not permitted" and never
     * looks at it again, so the lock would search forever. When location comes on, or the
     * receiver gives no sign of life at all, the request is made again.
     */
    private synchronized void checkLocation() {
        if (!locking) return;
        boolean on = gpsEnabled();
        if (!on) {
            if (gpsWasOn) Log.i(TAG, "Location is off");
            gpsWasOn = false;
            blocked = false;
            clearLive();
            publish(true);
            return;
        }
        long now = SystemClock.elapsedRealtime();
        if (!gpsWasOn) lastAnswer = now;
        // While location is off the system closes the app op for everybody, and opens it a
        // moment after the switch. So it only counts with location on and a silent receiver.
        boolean wasBlocked = blocked;
        blocked = now - lastAnswer >= BLOCKED_AFTER_MS && !appOpOpen();
        if (blocked != wasBlocked) {
            Log.i(TAG, blocked ? "The system blocks location for the app" : "Location is allowed again");
            publish(true);
        }
        long silent = now - lastSignOfLife;
        if (wasBlocked && !blocked && !answered) {
            silenceMs = SILENCE_MIN_MS;
        } else if (!gpsWasOn) {
            Log.i(TAG, "Location is on, asking for the GPS again");
            silenceMs = SILENCE_MIN_MS;
        } else if (silent < silenceMs) {
            silentBefore = false;
            return;
        } else if (answered && !silentBefore) {
            // The phone may just have slept, with the answers still in the queue behind
            // this check. A living request must not be cut, so look once more first.
            silentBefore = true;
            return;
        } else {
            Log.i(TAG, "Nothing from the GPS for " + silent + " ms, asking again");
            silenceMs = Math.min(silenceMs * 2, SILENCE_MAX_MS);
        }
        gpsWasOn = true;
        clearLive();
        releaseGps();
        try {
            requestGps();
        } catch (RuntimeException e) {
            // The next check tries again
            Log.e(TAG, "GPS request failed", e);
        }
        publish(true);
    }

    private void alive() {
        lastSignOfLife = SystemClock.elapsedRealtime();
        lastAnswer = lastSignOfLife;
        silenceMs = SILENCE_ALIVE_MS;
        answered = true;
        silentBefore = false;
    }

    /** Forget position and satellites, so nothing old is shown as live. */
    private void clearLive() {
        lastFix = null;
        lastStatus = null;
        ttffMs = -1;
        gotFix = false;
        engineTtffMs = -1;
    }

    private boolean appOpOpen() {
        return getSystemService(AppOpsManager.class).unsafeCheckOpNoThrow(
                AppOpsManager.OPSTR_FINE_LOCATION, Process.myUid(), getPackageName())
                == AppOpsManager.MODE_ALLOWED;
    }

    private static boolean satellitesInFix(GnssStatus st) {
        if (st == null) return false;
        for (int i = 0; i < st.getSatelliteCount(); i++) {
            if (st.usedInFix(i)) return true;
        }
        return false;
    }

    private synchronized void stopLocking() {
        if (!locking) return;
        locking = false;
        sRunning = false;
        sUsed = 0;
        sVisible = 0;
        sL5 = 0;
        if (receiverRegistered) {
            unregisterReceiver(locationSwitch);
            receiverRegistered = false;
        }
        handler.removeCallbacks(watch);
        handler.removeCallbacks(checkSwitch);
        releaseGps();
        Log.i(TAG, "GPS lock stopped");
        refreshTile();
    }

    private PendingIntent settingsIntent() {
        return PendingIntent.getActivity(this, 2,
                new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        Uri.fromParts("package", getPackageName(), null))
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
    }

    /** The lock cannot run: say why in a normal notification and leave no service behind. */
    private void fail(String title, String text) {
        nm.notify(NOTIF_ERROR_ID, new Notification.Builder(this, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_lock_sat)
                .setContentTitle(title)
                .setContentText(text)
                .setContentIntent(settingsIntent())
                .setAutoCancel(true)
                .build());
        shutdown();
        refreshTile();
    }

    private void shutdown() {
        stopLocking();
        stopForeground(STOP_FOREGROUND_REMOVE);
        stopSelf();
    }

    /** Updates the notification and the tile, at most once per second. Runs on the GPS thread. */
    private synchronized void publish(boolean force) {
        if (!locking) return;
        long now = SystemClock.elapsedRealtime();
        if (!force && now - lastPublish < INTERVAL_MS) return;
        lastPublish = now;

        // Answers already on their way when location was switched off are not live
        boolean gpsOn = gpsEnabled();
        if (!gpsOn) clearLive();
        sGpsOn = gpsOn;
        boolean isBlocked = gpsOn && blocked;
        boolean blockedChanged = isBlocked != sBlocked;
        sBlocked = isBlocked;

        // Dual-frequency chips report one entry per signal (L1 and L5 of the same
        // satellite), so count unique satellites by constellation + svid.
        Set<Integer> visibleSats = new HashSet<>();
        Set<Integer> usedSats = new HashSet<>();
        Set<Integer> l5Sats = new HashSet<>();
        int[] perConst = new int[CONST_NAMES.length];
        GnssStatus st = lastStatus;
        if (st != null) {
            for (int i = 0; i < st.getSatelliteCount(); i++) {
                int c = st.getConstellationType(i);
                int key = c * 1000 + st.getSvid(i);
                if (st.getCn0DbHz(i) > 0f) {
                    visibleSats.add(key);
                    if (isL5(st, i)) l5Sats.add(key);
                }
                if (st.usedInFix(i) && usedSats.add(key) && c >= 0 && c < perConst.length) {
                    perConst[c]++;
                }
            }
        }
        int used = usedSats.size();
        int visible = visibleSats.size();
        sUsed = used;
        sVisible = visible;
        sL5 = l5Sats.size();

        Location fix = lastFix;
        boolean locked = fix != null && now - lastFixElapsed < FIX_STALE_MS;

        String title;
        String text;
        if (!gpsOn) {
            title = "Location is off";
            text = "Turn on location, the satellites come by themselves";
        } else if (isBlocked) {
            title = "The system blocks location";
            text = "Tap and allow Location all the time";
        } else if (locked) {
            title = String.format(Locale.US, "%d/%d sats locked", used, visible);
            StringBuilder sb = new StringBuilder();
            if (fix.hasAccuracy()) sb.append(String.format(Locale.US, "±%.0f m", fix.getAccuracy()));
            if (sL5 > 0) {
                if (sb.length() > 0) sb.append(" · ");
                sb.append("L5 ").append(sL5);
            }
            for (int c = 1; c < perConst.length; c++) {
                if (perConst[c] == 0) continue;
                if (sb.length() > 0) sb.append(" · ");
                sb.append(CONST_NAMES[c]).append(' ').append(perConst[c]);
            }
            text = sb.toString();
        } else {
            title = String.format(Locale.US, "Searching satellites (%d/%d)", used, visible);
            text = "Keep the phone under open sky";
        }
        nm.notify(NOTIF_ID, buildNotification(title, text));

        if (used != lastTileUsed || locked != lastTileLocked || gpsOn != lastTileGpsOn || blockedChanged) {
            lastTileGpsOn = gpsOn;
            lastTileUsed = used;
            lastTileLocked = locked;
            refreshTile();
        }
    }

    /** L5 / E5a / B2a band, around 1176.45 MHz. */
    private static boolean isL5(GnssStatus st, int i) {
        if (!st.hasCarrierFrequencyHz(i)) return false;
        float f = st.getCarrierFrequencyHz(i);
        return f > 1.16e9f && f < 1.19e9f;
    }

    private Notification buildNotification(String title, String text) {
        PendingIntent stop = PendingIntent.getService(this, 1,
                new Intent(this, LockService.class).setAction(ACTION_STOP),
                PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
        Notification.Builder b = new Notification.Builder(this, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_lock_sat)
                .setContentTitle(title)
                .setContentText(text)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setCategory(Notification.CATEGORY_SERVICE)
                .setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
                .addAction(new Notification.Action.Builder((Icon) null, "Stop", stop).build());
        if (sBlocked) b.setContentIntent(settingsIntent());
        return b.build();
    }

    private void refreshTile() {
        LockTile.refresh(this);
    }

    /** Live status for the WebUI: dumpsys activity service io.github.nikakvo.gpslocker/.LockService */
    @Override
    protected void dump(FileDescriptor fd, PrintWriter pw, String[] args) {
        try {
            pw.println(statusJson().toString());
        } catch (JSONException e) {
            pw.println("{\"running\":false,\"error\":\"" + e.getMessage() + "\"}");
        }
        pw.flush();
    }

    private JSONObject statusJson() throws JSONException {
        long now = SystemClock.elapsedRealtime();
        JSONObject o = new JSONObject();
        o.put("running", locking);
        boolean gpsOn = gpsEnabled();
        o.put("gps_on", gpsOn);
        if (!locking) return o;
        o.put("blocked", gpsOn && blocked);

        o.put("uptime_ms", now - startedElapsed);
        o.put("ttff_ms", gpsOn ? ttffMs : -1);
        o.put("used", gpsOn ? sUsed : 0);
        o.put("visible", gpsOn ? sVisible : 0);
        o.put("l5", gpsOn ? sL5 : 0);

        Location f = gpsOn ? lastFix : null;
        if (f != null) {
            JSONObject fix = new JSONObject();
            fix.put("lat", f.getLatitude());
            fix.put("lon", f.getLongitude());
            if (f.hasAccuracy()) putNum(fix, "acc", f.getAccuracy());
            if (f.hasAltitude()) putNum(fix, "alt", f.getAltitude());
            if (f.hasSpeed()) putNum(fix, "speed", f.getSpeed());
            if (f.hasBearing()) putNum(fix, "bearing", f.getBearing());
            fix.put("age_ms", now - lastFixElapsed);
            o.put("fix", fix);
        }

        JSONArray sats = new JSONArray();
        GnssStatus st = gpsOn ? lastStatus : null;
        if (st != null) {
            for (int i = 0; i < st.getSatelliteCount(); i++) {
                JSONObject s = new JSONObject();
                s.put("c", st.getConstellationType(i));
                s.put("svid", st.getSvid(i));
                putNum(s, "cn0", st.getCn0DbHz(i));
                putNum(s, "el", st.getElevationDegrees(i));
                putNum(s, "az", st.getAzimuthDegrees(i));
                s.put("used", st.usedInFix(i));
                if (st.hasCarrierFrequencyHz(i)) putNum(s, "freq", st.getCarrierFrequencyHz(i));
                sats.put(s);
            }
        }
        o.put("sats", sats);
        return o;
    }

    private static void putNum(JSONObject o, String key, double v) throws JSONException {
        if (Double.isFinite(v)) o.put(key, Math.round(v * 10.0) / 10.0);
    }

    @Override
    public void onDestroy() {
        synchronized (this) {
            destroyed = true;   // a start still waiting on the GPS thread must not run any more
            stopLocking();
        }
        thread.quitSafely();
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }
}
