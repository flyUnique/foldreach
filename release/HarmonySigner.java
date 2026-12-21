import com.google.gson.JsonParser;
import com.ohos.entity.Mode;
import com.ohos.entity.SignAppParameters;
import com.ohos.entity.SignCode;
import com.ohos.entity.VerifyAppParameters;
import com.ohos.entity.VerifyProfileParameters;
import com.ohos.hapsigntool.HapSignTool;
import com.ohos.hapsigntool.error.ERROR;
import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.io.PrintStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.KeyStore;
import java.security.MessageDigest;
import java.security.cert.CertificateFactory;
import java.security.cert.X509Certificate;
import java.time.Instant;
import java.util.Arrays;
import java.util.HexFormat;

/** DevEco SDK adapter. Only mobile.py invokes this after independently inspecting both archives. */
public class HarmonySigner {
    public static void main(String[] args) throws Exception {
        if (args.length != 9) throw new IllegalArgumentException("Use mobile.py");
        var diagnostics = System.err;
        // Suppress SDK diagnostics that may include private paths or profile information.
        System.setOut(new PrintStream(OutputStream.nullOutputStream()));
        System.setErr(System.out);
        try {
            var store = Path.of(args[0]);
            String base = args[0].substring(0, args[0].length() - 4);
            var profile = Path.of(base + ".p7b");
            var chain = Path.of(base + ".cer");
            var temporary = Path.of(args[3]);
            checkProfile(profile, temporary.resolve("profile.json"));
            var certificate = certificate(chain, args[2]);
            char[] password;
            if (System.console() != null) {
                password = System.console().readPassword("密钥库密码（密钥使用相同密码）");
            } else {
                String line = new BufferedReader(new InputStreamReader(System.in)).readLine();
                password = line == null ? new char[0] : line.toCharArray();
            }
            if (password == null || password.length == 0) throw new IllegalArgumentException();
            try {
                var keys = KeyStore.getInstance(store.toFile(), password);
                if (!keys.isKeyEntry(args[1]) ||
                    !keys.getCertificate(args[1]).getPublicKey().equals(certificate.getPublicKey())) {
                    throw new IllegalArgumentException();
                }
                for (int i = 0; i < 2; i++) {
                    var sign = new SignAppParameters();
                    sign.setMode(Mode.LOCAL_SIGN);
                    sign.setKeyStoreFile(store.toString());
                    sign.setKeyAlias(args[1]);
                    sign.setKeystorePwd(password.clone());
                    sign.setKeyPwd(password.clone());
                    sign.setAppCertFile(chain.toString());
                    sign.setProfileFile(profile.toString());
                    sign.setCompatibleVersion(args[4]);
                    sign.setSignCode(SignCode.OPEN);
                    sign.setSignAlg("SHA256withECDSA");
                    sign.setInFile(args[i + 5]);
                    sign.setOutFile(args[i + 7]);
                    if (HapSignTool.signApp(sign).getErrCode() != ERROR.SUCCESS_CODE) throw new IllegalStateException();
                    verify(args[i + 7], temporary.resolve("check" + i), profile, args[2]);
                }
            } finally {
                Arrays.fill(password, '\0');
            }
        } catch (Exception error) {
            diagnostics.println("请检查鸿蒙应用市场发布 Profile、签名证书及密钥库。");
            System.exit(1);
        }
    }

    private static X509Certificate certificate(Path file, String pin) throws Exception {
        try (var stream = Files.newInputStream(file)) {
            var factory = CertificateFactory.getInstance("X.509");
            for (var value : factory.generateCertificates(stream)) {
                var certificate = (X509Certificate)value;
                certificate.checkValidity();
                byte[] digest = MessageDigest.getInstance("SHA-256").digest(certificate.getEncoded());
                if (HexFormat.of().formatHex(digest).equals(pin)) return certificate;
            }
            throw new IllegalArgumentException();
        }
    }

    private static void checkProfile(Path file, Path output) throws Exception {
        var request = new VerifyProfileParameters();
        request.setInFile(file.toString());
        request.setOutFile(output.toString());
        if (HapSignTool.verifyProfile(request).getErrCode() != ERROR.SUCCESS_CODE) throw new IllegalArgumentException();
        var report = JsonParser.parseString(Files.readString(output)).getAsJsonObject();
        var profile = report.getAsJsonObject("content");
        var dates = profile.getAsJsonObject("validity");
        long now = Instant.now().getEpochSecond();
        if (!report.get("verifiedPassed").getAsBoolean() ||
            !"org.foldreach.controller".equals(profile.getAsJsonObject("bundle-info").get("bundle-name").getAsString()) ||
            !"release".equals(profile.get("type").getAsString()) ||
            !"app_gallery".equals(profile.get("app-distribution-type").getAsString()) ||
            now < dates.get("not-before").getAsLong() || now >= dates.get("not-after").getAsLong()) {
            throw new IllegalArgumentException();
        }
    }

    private static void verify(String signed, Path check, Path profile, String pin) throws Exception {
        var request = new VerifyAppParameters();
        request.setInFile(signed);
        request.setOutCertChain(check + ".cer");
        request.setOutProfile(check + ".p7b");
        if (HapSignTool.verifyApp(request).getErrCode() != ERROR.SUCCESS_CODE ||
            Files.mismatch(profile, Path.of(check + ".p7b")) != -1) throw new IllegalStateException();
        certificate(Path.of(check + ".cer"), pin);
    }
}
