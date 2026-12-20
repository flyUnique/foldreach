package org.foldreach.controller;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.ContentResolver;
import android.content.ContentValues;
import android.net.Uri;
import android.os.Environment;
import android.os.Handler;
import android.os.Looper;
import android.provider.MediaStore;
import java.io.IOException;
import java.io.OutputStream;
import java.util.concurrent.Executor;
import java.util.function.BiConsumer;
import org.json.JSONObject;

/** Saves exactly one user-confirmed copy via the scoped Downloads collection. No storage permission or input path. */
final class DocumentSaver {
    private final Handler ui = new Handler(Looper.getMainLooper());
    private final Activity activity;
    private final Executor worker;
    private final Runnable timeout = this::cancel;
    private AlertDialog prompt;
    private SaveBuffer current;
    private BiConsumer<Boolean,String> pending;

    DocumentSaver(Activity activity, Executor worker) {
        this.activity = activity;
        this.worker = worker;
    }
    synchronized void handle(String op, JSONObject message, BiConsumer<Boolean,String> reply) throws Exception {
        String token = message.getString("fileID");
        switch (op) {
            case "saveStart":
                if (current != null) throw new IOException();
                current = new SaveBuffer(token,message.getString("name"),message.getInt("size"));
                ui.postDelayed(timeout,175000);
                break;
            case "saveChunk":
                if (current == null) throw new IOException();
                current.append(token,message.getInt("offset"),message.getString("data"));
                break;
            case "saveFinish":
                if (current == null) throw new IOException();
                current.finish(token);
                SaveBuffer file = current;
                pending = reply;
                ui.post(() -> confirm(file));
                return;
            case "saveCancel":
                if (current != null && current.id.equals(token)) cancel();
                break;
            default: throw new IOException();
        }
        reply.accept(true,null);
    }
    private synchronized void confirm(SaveBuffer file) {
        if (current != file || activity.isFinishing() || activity.isDestroyed()) return;
        prompt = new AlertDialog.Builder(activity).setTitle("保存到下载目录？")
                .setMessage(file.name + "\n\n文件将保存在 Download/Foldreach。请仅打开可信文件。")
                .setPositiveButton("保存",(dialog,which) -> worker.execute(() -> save(file)))
                .setNegativeButton("取消",(dialog,which) -> cancel())
                .setOnCancelListener(dialog -> cancel()).show();
    }
    private void save(SaveBuffer file) {
        ContentResolver resolver = activity.getContentResolver();
        Uri target = null;
        boolean saved = false;
        try {
            synchronized (this) { if (current != file) return; }
            ContentValues values = new ContentValues();
            values.put(MediaStore.Downloads.DISPLAY_NAME,file.name);
            values.put(MediaStore.Downloads.MIME_TYPE,"application/octet-stream");
            values.put(MediaStore.Downloads.RELATIVE_PATH,Environment.DIRECTORY_DOWNLOADS+"/Foldreach");
            values.put(MediaStore.Downloads.IS_PENDING,1);
            target = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI,values);
            if (target == null) throw new IOException();
            try (OutputStream output = resolver.openOutputStream(target,"w")) {
                if (output == null) throw new IOException();
                output.write(file.data);
            }
            values.clear();
            values.put(MediaStore.Downloads.IS_PENDING,0);
            synchronized (this) {
                if (current == file) saved = resolver.update(target,values,null,null) == 1;
            }
        } catch (IOException | RuntimeException ignored) {
            // Remove any unpublished item. Do not log provider, location or contents.
        } finally {
            if (target != null && !saved) {
                try { resolver.delete(target,null,null); } catch (RuntimeException ignored) { }
            }
            synchronized (this) {
                if (current == file) complete(saved,saved ? null : "storage");
            }
        }
    }
    private void complete(boolean ok,String reason) {
        ui.removeCallbacks(timeout);
        if (prompt != null) {
            AlertDialog active = prompt;
            ui.post(active::dismiss);
            prompt = null;
        }
        if (current != null) current.clear();
        current = null;
        if (pending != null) pending.accept(ok,reason);
        pending = null;
    }
    synchronized void cancel() { complete(false,null); }
}
