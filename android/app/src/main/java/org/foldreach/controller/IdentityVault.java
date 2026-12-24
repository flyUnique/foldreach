package org.foldreach.controller;

import android.content.Context;
import android.database.Cursor;
import android.database.sqlite.SQLiteDatabase;
import android.database.sqlite.SQLiteStatement;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.system.Os;
import android.util.AtomicFile;
import java.io.File;
import java.io.FileInputStream;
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
    private File databaseFile() throws Exception {
        if (!folder.isDirectory() && !folder.mkdirs()) throw new IOException("storage");
        Os.chmod(folder.getPath(),0700);
        return new File(folder,"devices.db");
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
        File database = databaseFile();
        if (database.exists()) return readDatabase(database);
        AtomicFile store = file();
        File current = store.getBaseFile();
        if (!current.exists() && !new File(current+".bak").exists()) return null;
        String clear = readLegacy(store);
        writeDatabase(clear, revision(clear), false);
        return clear;
    }

    synchronized void write(String clear,long previous) throws Exception {
        revision(clear);
        writeDatabase(clear, previous, true);
    }

    synchronized String rollbackToLegacy() throws Exception {
        AtomicFile store = file();
        if (!store.getBaseFile().exists() && !new File(store.getBaseFile()+".bak").exists()) throw new IOException("storage");
        String clear = readLegacy(store);
        File database = databaseFile();
        if (database.exists()) {
            File prior = new File(folder,"prior-" + java.util.UUID.randomUUID() + ".db");
            if (!database.renameTo(prior)) throw new IOException("storage");
            Os.chmod(prior.getPath(),0600);
        }
        writeDatabase(clear, revision(clear), false);
        return clear;
    }

    private String readLegacy(AtomicFile store) throws Exception {
        try (FileInputStream input = store.openRead()) {
            long length = input.getChannel().size();
            if (length <= 29 || length > 2097152) throw new IOException("storage");
            byte[] body = new byte[(int)length];
            new java.io.DataInputStream(input).readFully(body);
            return decrypt(body);
        }
    }

    private String decrypt(byte[] body) throws Exception {
        if (body.length <= 29 || body.length > 2097152 || body[0] != 1) throw new IOException("storage");
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.DECRYPT_MODE,secret(false),new GCMParameterSpec(128,Arrays.copyOfRange(body,1,13)));
        cipher.updateAAD(CONTEXT);
        String clear = new String(cipher.doFinal(body,13,body.length-13),StandardCharsets.UTF_8);
        revision(clear);
        return clear;
    }

    private String readDatabase(File database) throws Exception {
        SQLiteDatabase store = SQLiteDatabase.openDatabase(database.getPath(), null, SQLiteDatabase.OPEN_READWRITE);
        try (Cursor cursor = store.rawQuery("SELECT rev, body FROM device_book WHERE id = 1", null)) {
            if (!cursor.moveToFirst()) throw new IOException("storage");
            String clear = decrypt(cursor.getBlob(1));
            if (revision(clear) != cursor.getLong(0)) throw new IOException("storage");
            return clear;
        } finally { store.close(); }
    }

    private void writeDatabase(String clear,long previous,boolean checkPrevious) throws Exception {
        long nextRevision = revision(clear);
        File database = databaseFile();
        SQLiteDatabase store = SQLiteDatabase.openOrCreateDatabase(database, null);
        try {
            Os.chmod(database.getPath(),0600);
            try (Cursor mode = store.rawQuery("PRAGMA journal_mode=DELETE", null)) {
                if (!mode.moveToFirst() || !"delete".equalsIgnoreCase(mode.getString(0))) throw new IOException("storage");
            }
            store.execSQL("CREATE TABLE IF NOT EXISTS device_book (id INTEGER PRIMARY KEY, rev INTEGER NOT NULL, body BLOB NOT NULL)");
            store.beginTransaction();
            String old = null;
            try (Cursor cursor = store.rawQuery("SELECT body FROM device_book WHERE id = 1", null)) {
                if (cursor.moveToFirst()) old = decrypt(cursor.getBlob(0));
            }
            if (checkPrevious && (old == null ? 0 : revision(old)) != previous) throw new IOException("storage");
            if (nextRevision != previous + 1 && checkPrevious) throw new IOException("storage");
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(Cipher.ENCRYPT_MODE,secret(old == null && previous == 0));
            cipher.updateAAD(CONTEXT);
            byte[] encrypted = cipher.doFinal(clear.getBytes(StandardCharsets.UTF_8));
            byte[] iv = cipher.getIV();
            if (iv.length != 12) throw new IOException("storage");
            // Keep the same version + IV + authenticated ciphertext layout as decrypt() and devices.fr.
            byte[] body = new byte[1 + iv.length + encrypted.length];
            body[0] = 1;
            System.arraycopy(iv,0,body,1,iv.length);
            System.arraycopy(encrypted,0,body,1 + iv.length,encrypted.length);
            try (SQLiteStatement statement = store.compileStatement("INSERT OR REPLACE INTO device_book(id, rev, body) VALUES(1, ?, ?)")) {
                statement.bindLong(1,nextRevision);
                statement.bindBlob(2,body);
                statement.executeInsert();
            }
            store.setTransactionSuccessful();
        } finally {
            if (store.inTransaction()) store.endTransaction();
            store.close();
        }
    }
}
