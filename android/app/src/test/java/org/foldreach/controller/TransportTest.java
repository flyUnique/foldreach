package org.foldreach.controller;

import static org.junit.Assert.*;
import java.io.*;
import org.junit.Test;

public class TransportTest {
    @Test public void validatesEndpoints() throws Exception {
        for (String target : new String[]{"127.0.0.1", "10.0.01.1", "169.254.1.1", "100.128.1.1", "10.2.3.4:22"}) {
            assertThrows(IOException.class, () -> new Transport("lan",target));
        }
        for (String target : new String[]{"10.0.0.1", "localhost", "-invalid.name", "remote.example.org:443"}) {
            assertThrows(IOException.class, () -> new Transport("mesh",target));
        }
        assertEquals(46172,new Transport("lan","100.95.0.10").port());
        assertEquals(46173,new Transport("mesh","desk.example.org").port());
    }
    @Test public void enforcesFrameBoundsAndEOF() throws Exception {
        for (byte[] packet : new byte[][]{{0,0,0,0},{0,4,0,1},{0,0,0,2,1}}) {
            assertThrows(IOException.class, () -> Transport.readFrame(new DataInputStream(new ByteArrayInputStream(packet))));
        }
        byte[] payload = {1,2,3,4};
        ByteArrayOutputStream stream = new ByteArrayOutputStream();
        Transport.writeFrame(new DataOutputStream(stream),payload);
        assertArrayEquals(new byte[]{0,0,0,4,1,2,3,4},stream.toByteArray());
        assertArrayEquals(payload,Transport.readFrame(new DataInputStream(new ByteArrayInputStream(stream.toByteArray()))));
    }
}
