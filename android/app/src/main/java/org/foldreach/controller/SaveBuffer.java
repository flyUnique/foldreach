package org.foldreach.controller;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Base64;
import java.util.regex.Pattern;

/** One untrusted filename and at most 32 MiB, with no filesystem operations. */
final class SaveBuffer {
    private static final Pattern FORBIDDEN = Pattern.compile(
            "[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}\\\\/:*?\"<>|]|^[.\\s]|[.\\s]$|^(?i:con|prn|aux|nul|conin\\$|conout\\$|com\\p{N}|lpt\\p{N}) *(?:[.]|$)");
    final String id;
    final String name;
    final byte[] data;
    private boolean sealed;
    private int used;
    SaveBuffer(String id,String name,int size) throws IOException {
        if (!id.matches("[a-f0-9]{32}") || size < 1 || size > 33554432 || name.isEmpty() ||
                name.getBytes(StandardCharsets.UTF_8).length > 160 || FORBIDDEN.matcher(name).find()) throw new IOException();
        this.id = id;
        this.name = name;
        this.data = new byte[size];
    }
    void append(String token,int offset,String encoded) throws IOException {
        if (sealed || !id.equals(token) || used != offset || encoded.isEmpty() || encoded.length() > 262144) throw new IOException();
        byte[] bytes;
        try { bytes = Base64.getDecoder().decode(encoded); }
        catch (IllegalArgumentException e) { throw new IOException(); }
        try {
            if (bytes.length > data.length-used || !Base64.getEncoder().encodeToString(bytes).equals(encoded)) throw new IOException();
            System.arraycopy(bytes,0,data,used,bytes.length);
            used += bytes.length;
        } finally { Arrays.fill(bytes,(byte)0); }
    }
    byte[] finish(String token) throws IOException {
        if (sealed || !id.equals(token) || used != data.length) throw new IOException();
        sealed = true;
        return data;
    }
    void clear() { sealed = true; Arrays.fill(data,(byte)0); }
}
