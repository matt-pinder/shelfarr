# E-reader Delivery

Shelfarr can send an acquired ebook to a self-hosted [BookDrop](https://github.com/eitan12345om/book-drop) service. The e-reader shows a short-lived transfer code; enter it on that ebook's Library page in Shelfarr.

## Setup

The server Compose configuration builds BookDrop from a pinned upstream revision and publishes it on port `3001` at the server's LAN address (`192.168.1.153` by default). Set `BOOKDROP_BIND_IP` in the Compose environment if the server uses a different LAN address. Shelfarr reaches the service privately at `http://book-drop:3001`, configured by `SHELFARR_SETTING_BOOKDROP_URL`.

In Shelfarr, open **Admin → Settings → Integrations → BookDrop** and set **BookDrop Receiver URL** to the address your e-reader will open, such as `https://books.example.com/receive`, then choose **Save All**. This changes the receiver address displayed on ebook Library pages; it does not change Shelfarr's internal upload URL. You can alternatively set `SHELFARR_SETTING_BOOKDROP_RECEIVER_URL` in the Shelfarr container environment.

Open the receiving page in the e-reader's browser:

```text
http://<server-lan-ip>:3001/receive
```

In Shelfarr, open **Library**, select the acquired ebook, enter the four-character code shown by BookDrop, and choose **Send to e-reader**. Shelfarr uploads the ebook to BookDrop, which makes it available on the receiving device.

Shelfarr sends one file at a time and supports BookDrop's file types: EPUB, MOBI, AZW3, PDF, TXT, HTML, CBZ, CBR, PNG, JPG and JPEG. Directory or multi-file imports and audiobooks cannot be sent with this action. The code is used for that request only and is not stored by Shelfarr.

## Network and HTTPS

Port `3001` must be reachable from the e-reader. Keep direct access limited to your LAN. The BookDrop container accepts HTTP so Shelfarr can upload over the private Compose network and the reader can connect locally. If you publish it through a reverse proxy, terminate TLS there, redirect HTTP to HTTPS, and do not expose the container port directly to the internet. Add HSTS at the proxy if desired; `DISABLE_HSTS=1` is set for this internal-HTTP setup.

The transfer code is temporary, not a user account. Treat the BookDrop URL as a service that accepts uploads and protect it with network rules or additional proxy access controls appropriate for your setup.
