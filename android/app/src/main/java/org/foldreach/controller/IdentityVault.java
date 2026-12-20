package org.foldreach.controller;

import android.content.Context;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.system.Os;
import android.util.AtomicFile;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import java.util.Arrays;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;
import org.json.JSONObject;

/** The identity never leaves app-private storage in plaintext. Reject unknown formats or missing keys. */
final class IdentityVault {
    private static final String ALIAS = "org.foldreach.book.1";
    private static final byte[] CONTEXT = "foldreach/android/1".getBytes(StandardCharsets.UTF_8);
    private final File folder;

    IdentityVault(Context context) {
        folder = new File(context.getNoBackupFilesDir(),"devices");
    }
    private SecretKey secret(boolean create) throws Exception {
        KeyStore keys = KeyStore.getInstance("AndroidKeyStore");
        keys.load(null);
        if (keys.containsAlias(ALIAS)) return (SecretKey)keys.getKey(ALIAS,null);
        if (!create) throw new IOException("storage");
        KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES,"AndroidKeyStore");
        generator.init(new KeyGenParameterSpec.Builder(ALIAS,KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                .setKeySize(256).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build());
        return generator.generateKey();
    }
    private AtomicFile file() throws Exception {
        if (!folder.isDirectory() && !folder.mkdirs()) throw new IOException("storage");
        Os.chmod(folder.getPath(),0700);
        return new AtomicFile(new File(folder,"devices.fr"));
    }
    private static long revision(String clear) throws Exception {
        JSONObject object = new JSONObject(clear);
        int version = object.getInt("version");
        if ((version != 1 && version != 2) || object.getLong("revision") < 1 || clear.length() > 1048576) {
            throw new IOException("storage");
        }
        return object.getLong("revision");
    }

    synchronized String read() throws Exception {
        AtomicFile store = file();
        File current = store.getBaseFile();
        if (!current.exists() && !new File(current+".bak").exists()) return null;
        try (FileInputStream input = store.openRead()) {
            long length = input.getChannel().size();
            if (length <= 29 || length > 2097152) throw new IOException("storage");
            byte[] body = new byte[(int)length];
            new java.io.DataInputStream(input).readFully(body);
            if (body[0] != 1) throw new IOException("storage");
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(Cipher.DECRYPT_MODE,secret(false),new GCMParameterSpec(128,Arrays.copyOfRange(body,1,13)));
            cipher.updateAAD(CONTEXT);
            String clear = new String(cipher.doFinal(body,13,body.length-13),StandardCharsets.UTF_8);
            revision(clear);
            return clear;
        }
    }

    synchronized void write(String clear,long previous) throws Exception {
        String old = read();
        if ((old == null ? 0 : revision(old)) != previous || revision(clear) != previous + 1) throw new IOException("storage");
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.ENCRYPT_MODE,secret(old == null));
        cipher.updateAAD(CONTEXT);
        byte[] body = cipher.doFinal(clear.getBytes(StandardCharsets.UTF_8));
        if (cipher.getIV().length != 12) throw new IOException("storage");
        AtomicFile store = file();
        FileOutputStream output = store.startWrite();
        try {
            Os.fchmod(output.getFD(),0600);
            output.write(1);
            output.write(cipher.getIV());
            output.write(body);
            store.finishWrite(output);
        } catch (Exception failure) {
            store.failWrite(output);
            throw failure;
        }
    }
}
