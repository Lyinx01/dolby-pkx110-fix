package org.lunaris.dolby.info;

import android.content.Context;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.os.Handler;
import android.os.Looper;
import android.view.Gravity;
import android.view.HapticFeedbackConstants;
import android.view.ViewGroup;
import android.widget.LinearLayout;
import android.widget.TextView;
import androidx.compose.foundation.DarkThemeKt;
import androidx.compose.foundation.layout.SizeKt;
import androidx.compose.material.icons.Icons;
import androidx.compose.material.icons.filled.SpatialTrackingKt;
import androidx.compose.material3.ColorScheme;
import androidx.compose.material3.MaterialTheme;
import androidx.compose.runtime.Composer;
import androidx.compose.runtime.MutableState;
import androidx.compose.runtime.SnapshotStateKt;
import androidx.compose.runtime.internal.ComposableLambdaKt;
import androidx.compose.ui.Modifier;
import androidx.compose.ui.viewinterop.AndroidView_androidKt;
import java.lang.reflect.Method;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import kotlin.Unit;
import kotlin.jvm.functions.Function1;
import kotlin.jvm.functions.Function3;
import org.lunaris.dolby.ui.components.ModernComponentsKt;

/**
 * 杜比 App「高级」页里的 E-AC3 外放空间音频补偿卡片（模块 1.3.8+，文案同步 1.3.12 的 -4 dB 响度回调）：
 *   开关：开 = 给 E-AC3 加虚拟低频和响度/音色补偿（仅在系统空间音频用扬声器处理时生效），关 = 原声；
 *   4 档：关闭 / 1 清澈（约 +2 dB）/ 2 贴近杜比（约 +3.5 dB）/ 3 高响厚实（约 +5 dB），
 *   统一使用 0.5 ms 前瞻增益限幅，播放中即时生效。
 * 通过 audioinfo 后台小程序即时 setprop debug.mio.dolby.ddptune，并同步写入模块 config.conf 的 DDP_TUNE。
 */
public final class DdpSettingsRow {
    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    private static final ExecutorService WORKER = Executors.newSingleThreadExecutor(r -> {
        Thread t = new Thread(r, "ddp-cfg");
        t.setDaemon(true);
        return t;
    });
    private static final Map<String, Method> colorMethods = new HashMap<>();

    private static MutableState<Boolean> onState;
    private static MutableState<Integer> tuneState;
    private static MutableState<Boolean> availState;
    private static int lastOn = 2;
    private static boolean initialized = false;

    private DdpSettingsRow() {}

    /** 向后台小程序异步同步当前实时属性状态。 */
    public static void refresh() {
        WORKER.execute(() -> {
            Integer cfg = null;
            try {
                InfoClient.Answer a = InfoClient.ask("ddpcfg");
                cfg = AudioDump.parseDdpCfg(a.text);
            } catch (Exception ignored) {
            }
            final Integer res = cfg;
            MAIN.post(() -> {
                if (availState != null) availState.setValue(res != null);
                if (res != null) {
                    int tune = res;
                    if (tuneState != null) tuneState.setValue(tune);
                    if (onState != null) onState.setValue(tune != 0);
                    if (tune != 0) lastOn = tune;
                }
            });
        });
    }

    private static void sendCmd(String cmd) {
        WORKER.execute(() -> {
            boolean ok = false;
            try {
                InfoClient.Answer a = InfoClient.ask(cmd);
                ok = a.text != null && a.text.trim().equals("ok");
            } catch (Exception ignored) {
            }
            final boolean fOk = ok;
            MAIN.post(() -> {
                if (availState != null) availState.setValue(fOk);
            });
        });
    }

    private static final Function1<Boolean, Unit> ON_CHANGE = on -> {
        boolean v = Boolean.TRUE.equals(on);
        int mode;
        if (v) {
            mode = lastOn >= 1 && lastOn <= 3 ? lastOn : 2;
            lastOn = mode;
        } else {
            mode = 0;
        }
        if (onState != null) onState.setValue(v);
        if (tuneState != null) tuneState.setValue(mode);
        sendCmd("set_ddptune " + mode);
        return Unit.INSTANCE;
    };

    private static void onTuneSelect(int mode) {
        if (mode < 0 || mode > 3) return;
        if (mode != 0) lastOn = mode;
        if (tuneState != null) tuneState.setValue(mode);
        if (onState != null) onState.setValue(mode != 0);
        sendCmd("set_ddptune " + mode);
    }

    private static String tuneDesc(int mode, boolean zh, boolean avail) {
        String s;
        switch (mode) {
            case 1:
                s = zh ? "清澈：约 +2 dB 响度，轻度虚拟低频" : "Clear: ~+2 dB loudness, light virtual bass";
                break;
            case 2:
                s = zh ? "贴近杜比（推荐）：约 +3.5 dB 响度，中等虚拟低频，0.5 ms 前瞻限幅" : "Dolby-like (default): ~+3.5 dB, medium virtual bass, 0.5 ms look-ahead limiter";
                break;
            case 3:
                s = zh ? "高响厚实：约 +5 dB 响度，强虚拟低频，前瞻限幅不破音" : "Rich: ~+5 dB loudness, strong virtual bass, look-ahead limited";
                break;
            default:
                s = zh ? "关闭：原声直通，不做额外补偿" : "Off: raw passthrough";
                break;
        }
        if (!avail) {
            s += zh ? "（后台服务未响应，请确认 AUDIO_INFO=1）" : " (helper unavailable, check AUDIO_INFO=1)";
        }
        return s;
    }

    private static final class TunePickerView extends LinearLayout {
        private final float dp;
        private final TextView titleView;
        private final TextView descView;
        private final LinearLayout track;
        private final TextView[] btns = new TextView[4];
        private int selected = 2;

        TunePickerView(Context context) {
            super(context);
            this.dp = getResources().getDisplayMetrics().density;
            setOrientation(VERTICAL);
            setLayoutParams(new ViewGroup.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
            setPadding(dp(2), dp(8), dp(2), dp(4));

            titleView = new TextView(context);
            titleView.setTextSize(15f);
            titleView.setTypeface(Typeface.DEFAULT_BOLD);
            addView(titleView);

            descView = new TextView(context);
            descView.setTextSize(12.5f);
            descView.setPadding(0, dp(2), 0, dp(10));
            addView(descView);

            track = new LinearLayout(context);
            track.setOrientation(HORIZONTAL);
            track.setPadding(dp(4), dp(4), dp(4), dp(4));
            track.setLayoutParams(new LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
            addView(track);

            for (int i = 0; i < 4; i++) {
                final int mode = i;
                TextView b = new TextView(context);
                LayoutParams lp = new LayoutParams(0, dp(38), 1f);
                if (i > 0) lp.setMarginStart(dp(4));
                b.setLayoutParams(lp);
                b.setGravity(Gravity.CENTER);
                b.setTextSize(12.5f);
                b.setSingleLine(true);
                b.setOnClickListener(v -> {
                    v.performHapticFeedback(HapticFeedbackConstants.CONTEXT_CLICK);
                    onTuneSelect(mode);
                });
                btns[i] = b;
                track.addView(b);
            }
        }

        private int dp(float v) {
            return Math.round(v * dp);
        }

        void update(int mode, boolean zh, boolean avail,
                    int cTrack, int cPri, int cOnPri, int cOnSurf, int cOnSurfVar) {
            this.selected = mode;
            titleView.setText(zh ? "补偿档位（仅扬声器空间音频处理 E-AC3 时生效，实时）"
                    : "Compensation level (speaker spatial E-AC3 only, live)");
            titleView.setTextColor(cOnSurf);
            descView.setText(tuneDesc(mode, zh, avail));
            descView.setTextColor(cOnSurfVar);

            GradientDrawable trackBg = new GradientDrawable();
            trackBg.setColor(cTrack);
            trackBg.setCornerRadius(dp(16));
            track.setBackground(trackBg);

            String[] labels = zh
                    ? new String[]{"关闭", "1 清澈", "2 贴近", "3 厚实"}
                    : new String[]{"Off", "1 Clear", "2 Dolby", "3 Rich"};
            for (int i = 0; i < 4; i++) {
                boolean active = (i == selected);
                TextView b = btns[i];
                b.setText(labels[i]);
                b.setTextColor(active ? cOnPri : cOnSurfVar);
                b.setTypeface(active ? Typeface.DEFAULT_BOLD : Typeface.DEFAULT);
                if (active) {
                    GradientDrawable pill = new GradientDrawable();
                    pill.setColor(cPri);
                    pill.setCornerRadius(dp(12));
                    b.setBackground(pill);
                } else {
                    b.setBackground(null);
                }
            }
        }
    }

    @SuppressWarnings("unchecked")
    private static final Function3<Object, Composer, Integer, Unit> CONTENT = (Function3<Object, Composer, Integer, Unit>) (Object)
            ComposableLambdaKt.composableLambdaInstance(0x2d51a707, true, (Function3<Object, Composer, Integer, Unit>) (column, composer, changed) -> {
        if (onState == null) onState = SnapshotStateKt.mutableStateOf$default(false, null, 2, null);
        if (tuneState == null) tuneState = SnapshotStateKt.mutableStateOf$default(2, null, 2, null);
        if (availState == null) availState = SnapshotStateKt.mutableStateOf$default(true, null, 2, null);
        if (!initialized) {
            initialized = true;
            refresh();
        }
        boolean zh = AudioInfo.zh();
        boolean on = Boolean.TRUE.equals(onState.getValue());
        int tune = tuneState.getValue() != null ? tuneState.getValue() : 2;
        boolean avail = !Boolean.FALSE.equals(availState.getValue());

        String sub = on
                ? (zh ? "已开启：只在系统空间音频用扬声器处理时，给 E-AC3 加虚拟低频和响度/音色补偿（实时）"
                      : "On: virtual bass + loudness/tone compensation for E-AC3 when the spatializer uses speakers (live)")
                : (zh ? "关闭：E-AC3 外放空间音频保持原声" : "Off: raw E-AC3 speaker spatial audio");
        if (!avail) {
            sub += zh ? "（后台服务未响应，请确认 AUDIO_INFO=1）" : " (helper unavailable, check AUDIO_INFO=1)";
        }
        ModernComponentsKt.ModernSettingSwitch(
                zh ? "E-AC3 外放空间音频补偿" : "E-AC3 speaker spatial compensation",
                sub,
                on, ON_CHANGE, null,
                SpatialTrackingKt.getSpatialTracking(Icons.INSTANCE.getDefault()), composer, 0, 16);

        boolean dark = DarkThemeKt.isSystemInDarkTheme(composer, 0);
        ColorScheme cs = MaterialTheme.INSTANCE.getColorScheme(composer, 6);
        final int cTrack = readColor(cs, "getSurfaceContainerHighest-0d7_KjU", dark ? 0xFF33353D : 0xFFE3E5EC);
        final int cPri = readColor(cs, "getPrimary-0d7_KjU", dark ? 0xFFAAC7FF : 0xFF3B5BA9);
        final int cOnPri = readColor(cs, "getOnPrimary-0d7_KjU", dark ? 0xFF0A305F : 0xFFFFFFFF);
        final int cOnSurf = readColor(cs, "getOnSurface-0d7_KjU", dark ? 0xFFE3E2E6 : 0xFF1A1B20);
        final int cOnSurfVar = readColor(cs, "getOnSurfaceVariant-0d7_KjU", dark ? 0xFFC4C6D0 : 0xFF44474F);

        Modifier fillW = SizeKt.fillMaxWidth$default(Modifier.Companion, 0f, 1, null);
        AndroidView_androidKt.AndroidView(
                c -> {
                    TunePickerView v = new TunePickerView(c);
                    v.update(tune, zh, avail, cTrack, cPri, cOnPri, cOnSurf, cOnSurfVar);
                    return v;
                },
                fillW,
                v -> {
                    v.update(tune, zh, avail, cTrack, cPri, cOnPri, cOnSurf, cOnSurfVar);
                    return Unit.INSTANCE;
                },
                composer, 48, 0);
        return Unit.INSTANCE;
    });

    @SuppressWarnings("unchecked")
    public static final Function3<Object, Composer, Integer, Unit> ITEM = (Function3<Object, Composer, Integer, Unit>) (Object)
            ComposableLambdaKt.composableLambdaInstance(0x2d51a708, true, (Function3<Object, Composer, Integer, Unit>) (item, composer, changed) -> {
        ModernComponentsKt.ModernSettingsCard(
                AudioInfo.zh() ? "E-AC3 外放空间音频补偿" : "E-AC3 speaker spatial audio",
                SpatialTrackingKt.getSpatialTracking(Icons.INSTANCE.getDefault()),
                null, CONTENT, composer, 3072, 4);
        return Unit.INSTANCE;
    });

    private static int readColor(ColorScheme cs, String methodName, int fallback) {
        if (cs == null) return fallback;
        try {
            Method m = colorMethods.get(methodName);
            if (m == null) {
                m = cs.getClass().getMethod(methodName);
                colorMethods.put(methodName, m);
            }
            Object raw = m.invoke(cs);
            if (raw instanceof Long) {
                long ul = (Long) raw;
                if ((ul & 0x3FL) == 0L) return (int) (ul >>> 32);
                Method toArgb = Class.forName("androidx.compose.ui.graphics.ColorKt")
                        .getMethod("toArgb-8_81llA", long.class);
                return (Integer) toArgb.invoke(null, ul);
            }
        } catch (Throwable ignored) {
        }
        return fallback;
    }
}
