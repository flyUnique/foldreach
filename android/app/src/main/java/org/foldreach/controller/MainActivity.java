package org.foldreach.controller;

import android.Manifest;
import android.annotation.SuppressLint;
import android.app.Activity;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.res.Configuration;
import android.graphics.Color;
import android.graphics.Insets;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.view.View;
import android.view.WindowInsets;
import android.view.WindowInsetsController;
import android.view.WindowManager;
import android.webkit.PermissionRequest;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceRequest;
import android.webkit.WebResourceResponse;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.FrameLayout;
import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.util.Map;

/** A local controller surface with fixed packaged resources. No deep link or remote site can reach the native API. */
public final class MainActivity extends Activity {
    private static final String ORIGIN = "https://appassets.androidplatform.net";
    private static final String HOME = ORIGIN + "/index.html";
    private static final int PICK_IMAGE = 1, SCAN_CAMERA = 2;
    private static final Map<String,String> ASSETS = Map.of(
            "/index.html","text/html", "/app.js","text/javascript", "/app.css","text/css",
            "/icon.png","image/png", "/NOTICE.txt","text/plain");
    private WebView view;
    private NativeBridge bridge;
    private FrameLayout frame;
    private PermissionRequest camera;
    private ValueCallback<Uri[]> picker;
    private boolean foreground;
    private boolean imageOnly;

    @Override @SuppressLint("SetJavaScriptEnabled")
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        frame = new FrameLayout(this);
        view = new WebView(this);
        view.setSaveEnabled(false);
        view.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS);
        frame.addView(view, new FrameLayout.LayoutParams(-1,-1));
        setContentView(frame);
        if (Build.VERSION.SDK_INT >= 30) {
            getWindow().setDecorFitsSystemWindows(false);
            frame.setOnApplyWindowInsetsListener((v,insets) -> {
                Insets area = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout() | WindowInsets.Type.ime());
                v.setPadding(area.left,area.top,area.right,area.bottom);
                return WindowInsets.CONSUMED;
            });
        }
        updateAppearance();
        WebSettings settings = view.getSettings();
        settings.setJavaScriptEnabled(true);
        settings.setAllowFileAccess(false);
        settings.setAllowContentAccess(false);
        settings.setMixedContentMode(WebSettings.MIXED_CONTENT_NEVER_ALLOW);
        settings.setCacheMode(WebSettings.LOAD_NO_CACHE);
        settings.setJavaScriptCanOpenWindowsAutomatically(false);
        settings.setMediaPlaybackRequiresUserGesture(false);
        settings.setGeolocationEnabled(false);
        WebView.setWebContentsDebuggingEnabled(BuildConfig.DEBUG);
        view.setWebViewClient(new LocalClient());
        view.setWebChromeClient(new Chrome());
        bridge = new NativeBridge(this,new IdentityVault(this),
                getPackageManager().hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY),this::receive);
        view.addJavascriptInterface(bridge,"FoldreachNative");
        view.loadUrl(HOME);
    }
    private void receive(String encoded) {
        runOnUiThread(() -> {
            if (view != null && HOME.equals(view.getUrl())) {
                view.evaluateJavascript("window.foldreachReceive?.('"+encoded+"')",null);
            }
        });
    }
    private void updateAppearance() {
        boolean dark = (getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES;
        int surface = Color.parseColor(dark ? "#11131e" : "#f3f5fb");
        frame.setBackgroundColor(surface);
        view.setBackgroundColor(surface);
        if (Build.VERSION.SDK_INT >= 30) {
            int mask = WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS | WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS;
            WindowInsetsController controls = getWindow().getInsetsController();
            if (controls != null) controls.setSystemBarsAppearance(dark ? 0 : mask,mask);
        }
    }
    @Override public void onConfigurationChanged(Configuration configuration) {
        super.onConfigurationChanged(configuration);
        updateAppearance();
    }
    private final class LocalClient extends WebViewClient {
        @Override public boolean shouldOverrideUrlLoading(WebView v,WebResourceRequest request) { return true; }
        @Override public WebResourceResponse shouldInterceptRequest(WebView v,WebResourceRequest request) {
            Uri uri = request.getUrl();
            String name = uri.getPath();
            if ("GET".equals(request.getMethod()) && name != null && (ORIGIN+name).equals(uri.toString()) && ASSETS.containsKey(name)) {
                try {
                    return new WebResourceResponse(ASSETS.get(name),"UTF-8",getAssets().open(name.substring(1)));
                } catch (IOException ignored) { }
            }
            return new WebResourceResponse("text/plain","UTF-8",403,"Denied",Map.of(),new ByteArrayInputStream(new byte[0]));
        }
    }

    private final class Chrome extends WebChromeClient {
        @Override public boolean onShowFileChooser(WebView web, ValueCallback<Uri[]> callback, FileChooserParams params) {
            if (!foreground || !HOME.equals(web.getUrl())) return false;
            finishPick(null);
            picker = callback;
            imageOnly = java.util.Arrays.stream(params.getAcceptTypes()).anyMatch(value -> value.startsWith("image/"));
            Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                    .setType(imageOnly ? "image/*" : "*/*").putExtra(Intent.EXTRA_LOCAL_ONLY,true);
            try { startActivityForResult(intent,PICK_IMAGE); }
            catch (RuntimeException error) { finishPick(null); }
            return true;
        }
        @Override public void onPermissionRequest(PermissionRequest request) {
            String[] resources = request.getResources();
            if (!foreground || camera != null || !HOME.equals(view.getUrl()) ||
                    !((ORIGIN+"/").equals(request.getOrigin().toString()) || ORIGIN.equals(request.getOrigin().toString())) ||
                    resources.length != 1 || !PermissionRequest.RESOURCE_VIDEO_CAPTURE.equals(resources[0])) {
                request.deny();
                return;
            }
            camera = request;
            if (checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) finishCamera(true);
            else requestPermissions(new String[]{Manifest.permission.CAMERA},SCAN_CAMERA);
        }
        @Override public void onPermissionRequestCanceled(PermissionRequest request) {
            if (request == camera) camera = null;
        }
    }
    private void finishPick(Uri uri) {
        ValueCallback<Uri[]> pending = picker;
        picker = null;
        if (pending != null) pending.onReceiveValue(uri == null ? null : new Uri[]{uri});
    }
    private void finishCamera(boolean granted) {
        if (camera == null) return;
        if (granted && foreground && HOME.equals(view.getUrl())) camera.grant(new String[]{PermissionRequest.RESOURCE_VIDEO_CAPTURE});
        else camera.deny();
        camera = null;
    }
    @Override public void onRequestPermissionsResult(int code,String[] permissions,int[] grants) {
        super.onRequestPermissionsResult(code,permissions,grants);
        if (code == SCAN_CAMERA) finishCamera(grants.length == 1 && grants[0] == PackageManager.PERMISSION_GRANTED);
    }
    @Override protected void onActivityResult(int code,int result,Intent data) {
        super.onActivityResult(code,result,data);
        if (code != PICK_IMAGE || picker == null) return;
        Uri selection = null;
        try {
            Uri uri = result == RESULT_OK && data != null ? data.getData() : null;
            if (uri != null && "content".equals(uri.getScheme()) && HOME.equals(view.getUrl())) {
                String type = getContentResolver().getType(uri);
                if ((!imageOnly || type != null && type.startsWith("image/")) &&
                        !getPackageName().equals(uri.getAuthority()) && uri.getUserInfo() == null) selection = uri;
            }
        } catch (RuntimeException ignored) {
            // A document provider can disappear or revoke read access while the picker is visible.
        }
        finishPick(selection);
    }
    @Override protected void onStart() {
        super.onStart();
        foreground = true;
        bridge.resume();
        view.onResume();
    }
    @Override protected void onStop() {
        foreground = false;
        finishCamera(false);
        bridge.suspend();
        view.onPause();
        super.onStop();
    }
    @Override protected void onDestroy() {
        finishPick(null);
        finishCamera(false);
        bridge.close();
        frame.removeView(view);
        view.removeJavascriptInterface("FoldreachNative");
        view.destroy();
        view = null;
        super.onDestroy();
    }
}
