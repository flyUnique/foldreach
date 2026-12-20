package org.foldreach.controller;

import java.io.Closeable;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.util.Locale;
import java.util.regex.Pattern;
import javax.net.ssl.SSLParameters;
import javax.net.ssl.SSLSocket;
import javax.net.ssl.SSLSocketFactory;

/** A single private-LAN or authenticated TLS signaling connection. Closing it interrupts all pending I/O. */
final class Transport implements Closeable {
    static final int MAX_FRAME = 262144;
    private static final Pattern OCTET = Pattern.compile("0|[1-9][0-9]{0,2}");
    private static final Pattern LABEL = Pattern.compile("[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?");
    private final boolean mesh;
    private final String target;
    private final Socket tcp = new Socket();
    private DataInputStream input;
    private DataOutputStream output;

    Transport(String kind, String address) throws IOException {
        target = address.toLowerCase(Locale.ROOT);
        String[] parts = target.split("\\.", -1);
        mesh = "mesh".equals(kind);
        if (mesh) {
            check(target.length() <= 253 && parts.length >= 2 && parts[parts.length-1].matches("[a-z].*"));
            for (String label : parts) check(LABEL.matcher(label).matches());
        } else {
            check("lan".equals(kind) && parts.length == 4);
            for (String part : parts) check(OCTET.matcher(part).matches() && Integer.parseInt(part) <= 255);
            int a = Integer.parseInt(parts[0]), b = Integer.parseInt(parts[1]);
            check(a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168) ||
                    (a == 100 && b >= 64 && b <= 127));
        }
    }

    private static void check(boolean ok) throws IOException {
        if (!ok) throw new IOException("invalid");
    }

    int port() { return mesh ? 46173 : 46172; }

    void connect() throws IOException {
        tcp.setTcpNoDelay(true);
        tcp.connect(new InetSocketAddress(target,port()), 8000);
        tcp.setSoTimeout(9000);
        Socket link = tcp;
        if (mesh) {
            SSLSocketFactory factory = (SSLSocketFactory) SSLSocketFactory.getDefault();
            SSLSocket tls = (SSLSocket) factory.createSocket(tcp,target,port(),true);
            SSLParameters parameters = tls.getSSLParameters();
            parameters.setEndpointIdentificationAlgorithm("HTTPS");
            parameters.setProtocols(new String[]{"TLSv1.3"});
            tls.setSSLParameters(parameters);
            tls.startHandshake();
            link = tls;
        }
        link.setSoTimeout(160000);
        input = new DataInputStream(link.getInputStream());
        output = new DataOutputStream(link.getOutputStream());
    }

    static byte[] readFrame(DataInputStream input) throws IOException {
        int count = input.readInt();
        check(count > 0 && count <= MAX_FRAME);
        byte[] frame = new byte[count];
        input.readFully(frame);
        return frame;
    }
    static void writeFrame(DataOutputStream output, byte[] frame) throws IOException {
        check(frame.length > 0 && frame.length <= MAX_FRAME);
        output.writeInt(frame.length);
        output.write(frame);
        output.flush();
    }
    byte[] read() throws IOException { return readFrame(input); }
    synchronized void send(byte[] frame) throws IOException {
        check(output != null);
        writeFrame(output, frame);
    }
    @Override public void close() {
        try { tcp.close(); } catch (IOException ignored) { }
    }
}
