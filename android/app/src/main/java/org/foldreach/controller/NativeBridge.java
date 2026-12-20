package org.foldreach.controller;

import android.app.Activity;
import android.util.Base64;
import android.webkit.JavascriptInterface;
import java.io.Closeable;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.function.Consumer;
import java.util.regex.Pattern;
import org.json.JSONException;
import org.json.JSONObject;

/** Only the bundled, fixed-origin controller receives this bridge. Only confirmed downloads reach system storage. */
final class NativeBridge implements Closeable {
    private static final Pattern ID = Pattern.compile("[a-f0-9]{32}");
    private final Consumer<String> receiver;
    private final IdentityVault vault;
    private final DocumentSaver documents;
    private final ExecutorService storage = Executors.newSingleThreadExecutor();
    private final ExecutorService network = Executors.newFixedThreadPool(6);
    private final ExecutorService outgoing = Executors.newSingleThreadExecutor();
    private final Map<String,Transport> active = new HashMap<>();
    private final boolean camera;
    private volatile boolean suspended;
    private volatile boolean destroyed;

    NativeBridge(Activity owner, IdentityVault vault, boolean camera, Consumer<String> receiver) {
        this.receiver = receiver;
        this.vault = vault;
        this.documents = new DocumentSaver(owner,storage);
        this.camera = camera;
    }
    private void deliver(JSONObject packet) {
        if (!destroyed) receiver.accept(Base64.encodeToString(packet.toString().getBytes(StandardCharsets.UTF_8),Base64.NO_WRAP));
    }
    private void reply(String id, String reason, Object value) {
        try {
            deliver(new JSONObject().put("id",id).put("ok",reason == null).put("reason",reason)
                    .put("value",value == null ? JSONObject.NULL : value));
        } catch (JSONException ignored) { }
    }
    private void event(String topic, Object value) {
        try { deliver(new JSONObject().put("topic",topic).put("value",value == null ? JSONObject.NULL : value)); }
        catch (JSONException ignored) { }
    }

    @JavascriptInterface
    public void postMessage(String payload) {
        if (destroyed || payload == null || payload.length() > 2200000) return;
        String request = null;
        try {
            JSONObject data = new JSONObject(payload);
            String id = data.getString("id");
            if (!ID.matcher(id).matches()) return;
            request = id;
            String op = data.getString("op");
            switch (op) {
                case "info":
                    reply(id,null,new JSONObject().put("platform","android").put("host",false)
                            .put("addresses",new org.json.JSONArray()).put("unlocked",true)
                            .put("canControl",false).put("camera",camera));
                    return;
                case "saveStart":
                case "saveChunk":
                case "saveFinish":
                case "saveCancel":
                    synchronized (this) {
                        if (suspended || destroyed) throw new IOException();
                        documents.handle(op,data,(ok,reason) -> reply(id,reason,ok));
                    }
                    return;
                case "readBook":
                case "writeBook":
                    storage.execute(() -> {
                        try {
                            if ("readBook".equals(op)) reply(id,null,vault.read());
                            else {
                                vault.write(data.getString("book"),data.getLong("previous"));
                                reply(id,null,null);
                            }
                        } catch (Exception failure) { reply(id,"storage",null); }
                    });
                    return;
                default:
                    String socket = data.getString("socket");
                    if (!ID.matcher(socket).matches()) throw new IOException();
                    switch (op) {
                        case "open": open(id,socket,data.getJSONObject("route")); return;
                        case "close": remove(socket); reply(id,null,null); return;
                        case "write":
                            String content = data.getString("data");
                            if (content.length() > 349528 || suspended) throw new IOException();
                            outgoing.execute(() -> {
                                try {
                                    Transport link;
                                    synchronized (this) { link = active.get(socket); }
                                    if (link == null) throw new IOException();
                                    link.send(Base64.decode(content,Base64.NO_WRAP));
                                    reply(id,null,null);
                                } catch (Exception error) { remove(socket); reply(id,"closed",null); }
                            });
                            return;
                        default: throw new IOException();
                    }
            }
        } catch (Exception error) {
            if (request != null) reply(request,"invalid",null);
        }
    }
    private synchronized void open(String id, String socket, JSONObject route) throws Exception {
        if (active.size() >= 6 || active.containsKey(socket) || suspended || destroyed) throw new IOException();
        Transport link = new Transport(route.getString("kind"),route.getString("address"));
        active.put(socket,link);
        network.execute(() -> {
            boolean opened = false;
            try {
                link.connect();
                reply(id,null,null);
                opened = true;
                int bytes = 0;
                for (int i=0; i<8; i++) {
                    byte[] frame = link.read();
                    bytes += frame.length;
                    if (bytes > 2 * Transport.MAX_FRAME) break;
                    event("wire:"+socket,Base64.encodeToString(frame,Base64.NO_WRAP));
                }
            } catch (Exception error) {
                if (!opened) reply(id,"unavailable",null);
            } finally {
                link.close();
                synchronized (this) {
                    if (active.remove(socket,link)) event("wire:"+socket,null);
                }
            }
        });
    }
    private synchronized void remove(String socket) {
        Transport link = active.remove(socket);
        if (link != null) link.close();
    }
    synchronized void suspend() {
        suspended = true;
        documents.cancel();
        event("background",null);
        for (Transport link : active.values()) link.close();
        active.clear();
    }
    void resume() { suspended = false; }
    @Override public synchronized void close() {
        destroyed = true;
        suspend();
        network.shutdownNow();
        outgoing.shutdownNow();
        storage.shutdown();
    }
}
