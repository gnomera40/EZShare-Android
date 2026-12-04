package com.gnomera.ezshare.nativeapp;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.ByteArrayOutputStream;
import java.io.Closeable;
import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.util.HashSet;
import java.util.Locale;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.zip.ZipEntry;
import java.util.zip.ZipOutputStream;

final class BrowserShare implements Closeable {
    private static final int MAX_CLIENTS = 4;
    private final File[] files;
    private final String route = "/" + UUID.randomUUID().toString().substring(0, 8);
    private final ServerSocket listener;
    private final ExecutorService workers = Executors.newFixedThreadPool(MAX_CLIENTS);
    private final Set<Socket> clients = new HashSet<>();
    private boolean closed;

    BrowserShare(InetAddress address, String[] paths) throws IOException {
        files = new File[paths.length];
        for (int i = 0; i < paths.length; i++) {
            files[i] = new File(paths[i]);
        }
        ServerSocket socket = new ServerSocket();
        try {
            socket.bind(new InetSocketAddress(address, 8080));
        } catch (IOException unavailable) {
            socket.close();
            socket = new ServerSocket();
            try {
                socket.bind(new InetSocketAddress(address, 0));
            } catch (IOException failure) {
                socket.close();
                throw failure;
            }
        }
        listener = socket;
        new Thread(this::accept, "ezshare-browser-listener").start();
    }

    String address() {
        return listener.getInetAddress().getHostAddress() + ":" + listener.getLocalPort() + route;
    }

    private void accept() {
        try {
            while (true) {
                Socket client = listener.accept();
                synchronized (this) {
                    if (closed || clients.size() == MAX_CLIENTS) {
                        closeQuietly(client);
                        continue;
                    }
                    clients.add(client);
                    workers.execute(() -> serve(client));
                }
            }
        } catch (IOException stopped) {
            close();
        }
    }

    private void serve(Socket client) {
        try (Socket connection = client) {
            connection.setSoTimeout(5000);
            InputStream input = new BufferedInputStream(connection.getInputStream());
            OutputStream output = new BufferedOutputStream(connection.getOutputStream());
            String request = readRequest(input);
            if (request == null) return;
            String[] parts = request.split(" ", 3);
            if (parts.length != 3 || !parts[2].startsWith("HTTP/1.")) return;
            String path = parts[1];
            if (!parts[0].equals("GET")) {
                headers(output, "405 Method Not Allowed", "text/plain", null, 0);
            } else if (path.equals(route) || path.equals(route + "/")) {
                byte[] page = downloadPage().getBytes(StandardCharsets.UTF_8);
                headers(output, "200 OK", "text/html; charset=utf-8", null, page.length);
                output.write(page);
            } else if (files.length > 1 && path.equals(route + "/all")) {
                sendZip(output);
                return;
            } else {
                int index = fileIndex(path);
                if (index < 0) {
                    headers(output, "404 Not Found", "text/plain", null, 0);
                } else {
                    File file = files[index];
                    try (FileInputStream content = new FileInputStream(file)) {
                        headers(output, "200 OK", "application/octet-stream", file.getName(),
                                content.getChannel().size());
                        copy(content, output, new byte[64 * 1024]);
                    }
                }
            }
            output.flush();
        } catch (IOException disconnected) {
            // A stopped share or a disconnected browser ends the response.
        } finally {
            synchronized (this) {
                clients.remove(client);
            }
        }
    }

    private static String readRequest(InputStream input) throws IOException {
        ByteArrayOutputStream line = new ByteArrayOutputStream();
        String request = null;
        for (int remaining = 16 * 1024; remaining > 0; remaining--) {
            int next = input.read();
            if (next == -1) return null;
            if (next == '\n') {
                if (request == null) {
                    request = line.toString("US-ASCII").trim();
                } else if (line.size() == 0) {
                    return request;
                }
                line.reset();
            } else if (next != '\r') {
                line.write(next);
            }
        }
        return null;
    }

    private int fileIndex(String path) {
        String prefix = route + "/file/";
        if (!path.startsWith(prefix)) return -1;
        try {
            int index = Integer.parseInt(path.substring(prefix.length()));
            return index >= 0 && index < files.length ? index : -1;
        } catch (NumberFormatException invalid) {
            return -1;
        }
    }

    private String downloadPage() {
        StringBuilder page = new StringBuilder("<!doctype html><html lang='en'><meta charset='utf-8'>"
                + "<meta name='viewport' content='width=device-width, initial-scale=1'>"
                + "<title>EZShare downloads</title>"
                + "<style>body{font:1rem system-ui;max-width:40rem;margin:2rem auto;padding:0 1rem}"
                + "li{margin:1rem 0;overflow-wrap:anywhere}</style>"
                + "<h1>EZShare downloads</h1>");
        if (files.length > 1) {
            page.append("<p><a href='").append(route).append("/all'>Download all (.zip)</a></p>");
        }
        page.append("<ul>");
        for (int i = 0; i < files.length; i++) {
            page.append("<li><a href='").append(route).append("/file/").append(i).append("'>")
                    .append(files[i].getName().replace("&", "&amp;").replace("<", "&lt;")
                            .replace(">", "&gt;"))
                    .append("</a></li>");
        }
        return page.append("</ul></html>").toString();
    }

    private void sendZip(OutputStream output) throws IOException {
        headers(output, "200 OK", "application/zip", "EZShare.zip", -1);
        try (ZipOutputStream archive = new ZipOutputStream(output)) {
            archive.setLevel(0);
            Set<String> names = new HashSet<>();
            byte[] buffer = new byte[64 * 1024];
            for (File file : files) {
                String name = file.getName();
                int extension = name.lastIndexOf('.');
                String stem = extension > 0 ? name.substring(0, extension) : name;
                String suffix = extension > 0 ? name.substring(extension) : "";
                for (int copy = 2; !names.add(name.toLowerCase(Locale.ROOT)); copy++) {
                    name = stem + " (" + copy + ")" + suffix;
                }
                try (FileInputStream content = new FileInputStream(file)) {
                    archive.putNextEntry(new ZipEntry(name));
                    copy(content, archive, buffer);
                    archive.closeEntry();
                }
            }
        }
    }

    private static void copy(InputStream input, OutputStream output, byte[] buffer)
            throws IOException {
        int count;
        while ((count = input.read(buffer)) != -1) {
            output.write(buffer, 0, count);
        }
    }

    private static void headers(OutputStream output, String status, String type, String name,
            long length) throws IOException {
        String headers = "HTTP/1.1 " + status + "\r\nConnection: close\r\nCache-Control: no-store"
                + "\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff"
                + "\r\nContent-Type: " + type + "\r\n";
        if (length >= 0) headers += "Content-Length: " + length + "\r\n";
        if (name != null) {
            String encoded = URLEncoder.encode(name, "UTF-8").replace("+", "%20").replace("*", "%2A");
            headers += "Content-Disposition: attachment; filename*=UTF-8''" + encoded + "\r\n";
        }
        output.write((headers + "\r\n").getBytes(StandardCharsets.US_ASCII));
    }

    @Override
    public synchronized void close() {
        if (closed) return;
        closed = true;
        closeQuietly(listener);
        for (Socket client : clients) closeQuietly(client);
        workers.shutdownNow();
    }

    private static void closeQuietly(Closeable resource) {
        try {
            resource.close();
        } catch (IOException ignored) { }
    }
}
