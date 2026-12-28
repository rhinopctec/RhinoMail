<img src="branding/logo.png" alt="RhinoMail logo" width="128">

# RhinoMail

**Email server and webmail by RhinoPCTec** - installed with one command.

Runs a complete email server on a Linux machine with Docker, using
[docker-mailserver](https://github.com/docker-mailserver/docker-mailserver): sending, receiving, spam filtering,
DKIM signing and blocking of password guessing. Read mail in a browser with
[Roundcube](https://roundcube.net) webmail, or in Outlook, Thunderbird or on a phone.

**Setting it up for real mail?** Follow the [complete setup guide](docs/cloudflare-smtp2go-setup.md): receiving through Cloudflare
and sending through SMTP2GO, without opening any ports.

## Quick start

On a Linux server with Docker, as root:

```bash
curl -fsSL https://raw.githubusercontent.com/rhinopctec/RhinoMail/main/install.sh | bash
```

This sets up `mail.rhinopctec.pro` in `~/docker/rhinomail` with the mailboxes `admin@`, `support@` and
`ralph@rhinopctec.pro`, then prints their passwords, the mail app settings and the DNS records to add. Run it again to update; it keeps your mail and settings.

With a trusted certificate (the domain must be on Cloudflare; the token needs "Edit zone DNS" for that domain only):

```bash
curl -fsSL https://raw.githubusercontent.com/rhinopctec/RhinoMail/main/install.sh | CF_API_TOKEN=... bash
```

For another domain, end the command with `| MAIL_HOST=mail.example.com MAIL_ADMIN=you@example.com bash`.
Add `MAIL_USERS="one@example.com two@example.com"` for more mailboxes.

The one-line command only works while this repository is public. If it is private, copy `install.sh` to the server and
run `bash install.sh`, with any settings in front.

## Webmail

Open `http://<server-ip>:8895` and sign in with your email address and password. `WEBMAIL_PORT=8899` picks another port
and `WEBMAIL_PORT=none` turns webmail off.

That address is **not encrypted**, so use it only on a network you trust, and do not forward the port on your router.
To use webmail from anywhere, publish it over HTTPS with a Cloudflare tunnel: add a public hostname such as
`webmail.rhinopctec.pro` that points to `http://<server-ip>:8895`, and protect it with an Access application.

**Your own name and logo:** add `MAIL_BRAND="Your Company Mail" MAIL_LOGO=https://example.com/logo.png` when installing. The
logo must be a square PNG of up to 256 pixels; a file on the server works too. Both are remembered.

## Receive mail through Cloudflare, without open ports

A tunnel cannot carry normal mail delivery (port 25). Instead, Cloudflare Email Routing receives your mail, and a small
Worker passes each message through the tunnel to RhinoMail. If your server is offline, the Worker keeps the mail in your
Cloudflare account and tries again every five minutes, for up to 14 days.

1. **Tunnel:** add a public hostname, for example `rhinomail-inbound.rhinopctec.pro`, type `HTTP`, URL
   `<server-ip>:8896`. Do not put an Access application on it: the Worker signs in with its own secret.
2. **Token:** in Cloudflare go to My Profile, API Tokens, Create Token, and use the template *Edit Cloudflare Workers*.
3. **Install:**

   ```bash
   curl -fsSL https://raw.githubusercontent.com/rhinopctec/RhinoMail/main/install.sh | MAIL_INBOUND=rhinomail-inbound.rhinopctec.pro CF_WORKERS_TOKEN=... bash
   ```

   The token is used once and not stored, so you can delete it afterwards.
4. **Email Routing:** in the Cloudflare dashboard turn on Email Routing for your domain, then set the *catch-all* rule to
   *Send to a Worker*, with the Worker name that the installer prints. From then on all mail for the domain comes to RhinoMail.

Mail to an address that does not exist is refused, as usual. To see what happened to a message, run
`docker logs rhinomail-inbound`, or open the Worker's logs in Cloudflare. If that log says it `cannot read the
sender's address`, mail is still delivered, but without spam filtering; please report it. Sending still needs a relay service (below).

### Send a copy to Gmail

Mail can stay in the mailbox and also go to another address:

1. In Cloudflare open **Email Routing > Destination addresses**, add the target address, and click the link in the message
   that Cloudflare sends there. Without this, nothing is forwarded.
2. Run the installer with `MAIL_FORWARD="info@example.com=someone@gmail.com"` and `CF_WORKERS_TOKEN=...`. Separate several
   pairs with spaces; the same address can go to more than one target. `MAIL_FORWARD=none` turns it off.

Copies are sent by Cloudflare, so they do not count towards a relay service's limit. Mail that the server refuses, such as
obvious spam, is not forwarded.

## Before using it on the internet

This is for a server that other mail servers reach directly. With the Cloudflare route above, skip steps 1 to 4 here.

1. **Port 25 must be open in both directions.** Many home and office internet providers block it. If outgoing port 25
   is blocked, use a relay service (below). If incoming is blocked, other servers cannot deliver to you.
2. **Forward ports 25, 465, 587 and 993** from your router to the server if it is behind one.
3. **Add the DNS records** from `~/docker/rhinomail/dns-records.txt`. Changing the MX record moves *all* mail for that
   domain to this server.
4. **Ask your provider for reverse DNS (PTR).** Without it, Gmail and Outlook often reject mail or mark it as spam.
5. **Use a trusted certificate**, otherwise mail apps show a warning. Use `CF_API_TOKEN` as above, or without Cloudflare
   `MAIL_TLS=http`, which needs port 80 free on the server and reachable from the internet.

Sending through a relay service:

```bash
curl -fsSL https://raw.githubusercontent.com/rhinopctec/RhinoMail/main/install.sh | MAIL_RELAY=smtp.example.net:587 RELAY_USER=... RELAY_PASSWORD=... bash
```

All settings are listed at the top of `install.sh`. They are remembered, so you only give one again to change it.

## Everyday tasks

```bash
docker exec -it rhinomail setup email add someone@rhinopctec.pro       # new mailbox, asks for a password
docker exec -it rhinomail setup email update someone@rhinopctec.pro    # change a password
docker exec -it rhinomail setup alias add info@rhinopctec.pro admin@rhinopctec.pro
docker exec -it rhinomail setup help                                   # everything else
docker logs --tail 100 rhinomail                                        # what happened to a message
```

**Back up** the whole `~/docker/rhinomail` folder. It holds all mail, passwords and private keys, so keep the copy private.

## Tests

`.github/workflows/test.yml` installs the server on a clean Linux machine, then checks that mail is delivered and signed,
that strangers cannot send through it, that senders cannot be faked, that webmail can sign in and send, and that updating keeps mail and settings.
