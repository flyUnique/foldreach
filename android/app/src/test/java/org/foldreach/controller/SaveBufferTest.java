package org.foldreach.controller;

import static org.junit.Assert.*;
import java.io.IOException;
import org.junit.Test;

public class SaveBufferTest {
    private static final String ID = "0123456789abcdef0123456789abcdef";

    @Test public void rejectsPathsIncompleteDataAndStaleOffsets() throws Exception {
        for (String name : new String[]{"../1","a/b","a:b",".secret","unsafe.","a\u202eexe","", "CON.pdf"}) {
            assertThrows(IOException.class, () -> new SaveBuffer(ID,name,1));
        }
        assertThrows(IOException.class, () -> new SaveBuffer(ID,"file",33554433));
        SaveBuffer file = new SaveBuffer(ID,"试验.bin",4);
        assertThrows(IOException.class, () -> file.append(ID,1,"AA=="));
        assertThrows(IOException.class, () -> file.append("bad",0,"AA=="));
        file.append(ID,0,"AQI=");
        assertThrows(IOException.class, () -> file.finish(ID));
        assertThrows(IOException.class, () -> file.append(ID,0,"AQI="));
        file.append(ID,2,"AwQ=");
        assertArrayEquals(new byte[]{1,2,3,4},file.finish(ID));
        assertThrows(IOException.class, () -> file.finish(ID));
        file.clear();
        assertArrayEquals(new byte[4],file.data);
    }
}
