package com.justalk.cloud.avatar;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;

public final class ZpandHttp {
    private static native void notifyStatus(int connectionId, int status);

    private final List<Part> parts = new ArrayList<>();
    private HttpURLConnection connection;
    private String boundary;
    private String body;
    private int connectionId;

    ZpandHttp() {}
    ZpandHttp(String ignoredHost) {}

    public boolean open(int id, String url, boolean tls, boolean post) {
        try {
            connectionId = id;
            connection = (HttpURLConnection) new URL(url).openConnection();
            connection.setRequestMethod(post ? "POST" : "GET");
            connection.setRequestProperty("Accept-Encoding", "identity");
            connection.setDoInput(true);
            connection.setDoOutput(post);
            connection.setUseCaches(false);
            return true;
        } catch (Exception ignored) {
            return false;
        }
    }

    public void close() { disconnect(); }

    public void setProperty(String key, String value) {
        if (connection != null) connection.setRequestProperty(key, value);
    }

    public void setConfig(String key, String value) {
        if ("boundary".equals(key)) boundary = value;
    }

    public void setBody(String header, String content, boolean file) {
        parts.add(new Part(header, content, file));
    }

    public String getBody() { return body; }

    public void connect() {
        new Thread(() -> {
            int status = -1;
            try {
                if (connection.getDoOutput()) writeBody();
                status = connection.getResponseCode();
                try (BufferedInputStream input = new BufferedInputStream(connection.getInputStream())) {
                    ByteArrayOutputStream bytes = new ByteArrayOutputStream();
                    copy(input, bytes);
                    body = bytes.toString(StandardCharsets.UTF_8.name());
                }
            } catch (Exception ignored) {
            } finally {
                notifyStatus(connectionId, status);
            }
        }, "JustalkHttp").start();
    }

    public void disconnect() {
        if (connection != null) {
            connection.disconnect();
            connection = null;
        }
    }

    private void writeBody() throws Exception {
        try (BufferedOutputStream output = new BufferedOutputStream(connection.getOutputStream())) {
            for (Part part : parts) {
                if (boundary != null && !boundary.isEmpty()) {
                    output.write(("\r\n--" + boundary + "\r\n").getBytes(StandardCharsets.UTF_8));
                }
                output.write(part.header.getBytes(StandardCharsets.UTF_8));
                if (part.file) {
                    try (FileInputStream input = new FileInputStream(new File(part.content))) {
                        copy(input, output);
                    }
                } else {
                    output.write(part.content.getBytes(StandardCharsets.UTF_8));
                }
            }
            if (boundary != null && !boundary.isEmpty()) {
                output.write(("\r\n--" + boundary + "--").getBytes(StandardCharsets.UTF_8));
            }
        }
    }

    private static void copy(java.io.InputStream input, java.io.OutputStream output)
            throws Exception {
        byte[] buffer = new byte[8192];
        int count;
        while ((count = input.read(buffer)) != -1) output.write(buffer, 0, count);
    }

    private static final class Part {
        final String header;
        final String content;
        final boolean file;

        Part(String header, String content, boolean file) {
            this.header = header;
            this.content = content;
            this.file = file;
        }
    }
}
