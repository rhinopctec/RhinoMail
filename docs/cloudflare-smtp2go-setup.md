# Complete setup: RhinoMail with Cloudflare and SMTP2GO

This guide sets up a full email server **without opening any ports** on your router or firewall:

- **Receiving:** internet → Cloudflare Email Routing → Cloudflare Worker → Cloudflare tunnel → RhinoMail
- **Sending:** RhinoMail → SMTP2GO → internet
- **Webmail:** browser → Cloudflare tunnel → RhinoMail

The steps use these example values. Replace them with your own everywhere:

| Example | Meaning |
|---|---|
| `example.com` | your domain |
| `mail.example.com` | name of the mail server |
| `webmail.example.com` | web address for reading mail |
| `rhinomail-inbound.example.com` | address the Worker delivers mail to |
| `<server-ip>` | address of the Docker server on your own network |

## Before you start

You need:

- A Linux server with Docker and Docker Compose, and root access to it.
- A domain whose DNS is on Cloudflare.
- A Cloudflare tunnel that is running and can reach the server.
- A free [SMTP2GO](https://www.smtp2go.com) account. In December 2026 the free plan allowed 1,000 emails a month and
  200 a day.

> **Step 4 moves all mail for the domain to this server.** If the domain already has mailboxes somewhere else, create
> them in RhinoMail and copy the old mail first.

**If you have more than one Cloudflare account or server:** write down which account holds the domain, and which tunnel
reaches the server. Everything below must be done in that account and on that tunnel. The account ID is the long code
in the dashboard address: `dash.cloudflare.com/<account-id>/...`

## 1. Install RhinoMail

On the server, as root, download the installer and then run it:

```bash
curl -fsSL https://raw.githubusercontent.com/rhinopctec/RhinoMail/main/install.sh -o ~/rhinomail-install.sh
```

```bash
MAIL_HOST=mail.example.com MAIL_ADMIN=admin@example.com MAIL_USERS="support@example.com" bash ~/rhinomail-install.sh
```

Save the mailbox passwords it prints; they are shown only once. The installer remembers its settings, so later runs
need only the ones you want to change.

**Check:** open `http://<server-ip>:8895` on your own network and sign in.

## 2. Add two addresses to the tunnel

In Cloudflare, open **Networking > Tunnels**, choose the tunnel that reaches this server, and add two published
applications under **Routes**:

| Hostname | Service |
|---|---|
| `webmail.example.com` | `http://<server-ip>:8895` |
| `rhinomail-inbound.example.com` | `http://<server-ip>:8896` |

- Protecting the webmail address with a Cloudflare Access application is a good idea.
- Do **not** put Access on the `rhinomail-inbound` address. The Worker could not get through; it uses its own secret.

**Check:** under **DNS > Records**, both names must be CNAMEs to `<tunnel-id>.cfargotunnel.com`, with the ID of *this*
tunnel. If a name was used on another tunnel before, the record can still point there. Edit its target to fix that.

## 3. Install the Worker that receives mail

1. In Cloudflare open **My Profile > API Tokens > Create Token** and use the template **Edit Cloudflare Workers**.
   Under *Account Resources* choose only the account that holds the domain. Finish all the pages, then copy the whole
   token from the last one.
2. On the server, run this line. It asks for the token, which stays hidden:

   ```bash
   read -rsp 'Cloudflare token: ' T; echo; MAIL_INBOUND=rhinomail-inbound.example.com CF_ACCOUNT_ID=<account-id> CF_WORKERS_TOKEN="$T" bash ~/rhinomail-install.sh; unset T
   ```

   It should say `Worker: installed just now.`
3. Delete the token in Cloudflare. It was needed only for this step, and the Worker does not use it. Reinstalling the
   Worker later takes a new token.

**Check:** `https://rhinomail-inbound.example.com` must show `RhinoMail inbound is running`.

## 4. Turn on Email Routing

1. In Cloudflare open the domain's **Email Routing** and turn it on. Let Cloudflare add its MX and SPF records, and
   remove MX records of an earlier mail service.
2. Under the routing rules, edit the **catch-all address**: action **Send to a Worker**, destination
   `rhinomail-inbound-example-com` (the installer prints the exact name), and make sure it is **active**. It starts as *Drop*, which silently throws mail away.

**Check:** wait a minute, then send a message from Gmail to one of your mailboxes. It should appear in webmail. Mail
sent just before the change can still be dropped, so send a new message instead of waiting for an old one.

## 5. Verify the domain at SMTP2GO

1. In SMTP2GO open **Sending > Verified Senders > Add a sender domain** and enter `example.com`.
2. Choose **Set up manually**. The automatic option gives another company access to your DNS.
3. SMTP2GO shows three CNAME records. Add them in Cloudflare under **DNS > Records**. The numbers are different for
   every account, so copy yours:

   | Type | Name | Target | Proxy status |
   |---|---|---|---|
   | CNAME | `em1234567` | `return.smtp2go.net` | **DNS only** |
   | CNAME | `s1234567._domainkey` | `dkim.smtp2go.net` | **DNS only** |
   | CNAME | `link` | `track.smtp2go.net` | **DNS only** |

   Cloudflare turns the proxy on by default. Switch it off (grey cloud) for all three.
4. Back in SMTP2GO, click **Verify**. All three records should get a green tick.

## 6. Create the SMTP user and connect RhinoMail

1. In SMTP2GO open **Sending > SMTP Users**. The **Continue** button only closes the introduction. Click **Add new**,
   copy the username and password, then click **Add SMTP User**. Check that the user appears in the list.

   This is **not** your SMTP2GO website login.
2. On the server, run this line. It asks for both, and the password stays hidden:

   ```bash
   read -rp 'SMTP2GO username: ' U; read -rsp 'SMTP2GO password: ' P; echo; MAIL_RELAY=mail.smtp2go.com:587 RELAY_USER="$U" RELAY_PASSWORD="$P" bash ~/rhinomail-install.sh; unset P
   ```

   Use port 587. The installer refuses 465.
3. Restart the mail server. Without this, a changed password alone may not be picked up:

   ```bash
   docker restart rhinomail
   ```

## 7. Add the remaining DNS records

The installer prints these, and keeps them in `~/docker/rhinomail/dns-records.txt`. Add them in Cloudflare:

| Type | Name | Content |
|---|---|---|
| TXT | `_dmarc` | `v=DMARC1; p=none; rua=mailto:postmaster@example.com` |
| TXT | `mail._domainkey` | the long value starting with `v=DKIM1` from `dns-records.txt` |

**SPF needs no change.** Leave it as Cloudflare made it: `v=spf1 include:_spf.mx.cloudflare.net ~all`. The installer
also suggests `include:YOUR-RELAY-SERVICE`; ignore that with SMTP2GO, because its `em...` record already covers SPF.

`p=none` only reports and blocks nothing. The reports go to `postmaster@`, which the installer forwards to the first
mailbox.

## 8. Test everything

1. **Sending:** write from webmail to a Gmail address. It should arrive; check Spam too. If it is there, open it and
   click *Not spam*, which helps while the domain is new.
2. **Signing:** in Gmail open that message, then the three dots, **Show original**. SPF, DKIM and DMARC must all say
   **PASS**.
3. **Receiving:** answer it from Gmail and check that the answer arrives in webmail.
4. **On the server:** the newest lines of this should end in `status=sent`:

   ```bash
   grep -h 'postfix/smtp\[.*status=' ~/docker/rhinomail/data/logs/mail.log | tail -5
   ```

5. **At SMTP2GO:** **Reports > Activity** should show the messages as *Delivered*.

## 9. Finish

- Check that the Cloudflare token from step 3 is deleted.
- Back up the whole `~/docker/rhinomail` folder. It holds all mail, passwords and private keys, so keep the copy
  private.

## A second server for another domain

Follow this guide again on the other server, with the other domain. Both can use the same Cloudflare and SMTP2GO
accounts:

- Each domain gets its own Worker, named after the domain, so the servers do not disturb each other. Only
  `rhinopctec.pro` and installs from before this was added use the plain name `rhinomail-inbound`. **Download the
  installer again first:** an old copy would overwrite the other server's Worker.
- Use hostnames under the new domain in step 2, on the tunnel that reaches the new server.
- At SMTP2GO, add the new domain as another sender domain and create a separate SMTP user. The monthly and daily limits
  are shared by the whole account.

## When something goes wrong

### Receiving

| What you see | Cause and fix |
|---|---|
| Sender gets `550 5.1.1 Address does not exist` | The mailbox does not exist, or Email Routing has no active rule for it. Check the mailbox and the catch-all rule (step 4). |
| Mail disappears with no error | The catch-all rule is still set to *Drop*. Change it to *Send to a Worker*. |
| `https://rhinomail-inbound...` does not answer | The DNS record points to another tunnel, or the route has the wrong address or port (step 2). |
| Installer: Cloudflare error `6003` or `6111` | The token is incomplete. Create a new one and copy all of it. |
| Installer: `More than one account available` | Add `CF_ACCOUNT_ID=<account-id>`, with the account that holds the domain. |
| The Worker is not offered in the catch-all rule | It was installed in another Cloudflare account. Install it again with the right `CF_ACCOUNT_ID`. |
| `cannot read the sender's address` in the receiver's log | Mail still arrives, but without spam filtering. |

To follow a message, look at the Worker's logs in Cloudflare, then at `docker logs rhinomail-inbound`. If the server is
offline, the Worker keeps mail and tries again every 15 minutes for up to 14 days.

### Sending

| `status=` line in the log | Cause and fix |
|---|---|
| `535 Incorrect authentication data` | Wrong username or password, or the SMTP user was never saved in SMTP2GO. Do step 6 again. |
| `Host or domain name not found` | `MAIL_RELAY` is wrong, for example an example value was left in. Do step 6 again. |
| `status=deferred` | Not lost: the server keeps trying. After fixing the cause, run the command below. |

```bash
docker exec rhinomail postconf relayhost     # must show [mail.smtp2go.com]:587
docker exec rhinomail postqueue -p           # messages still waiting
docker exec rhinomail postqueue -f           # try to send them now
```

### Installing

`curl: (23) Failure writing output to destination` means the one-line `curl ... | bash` was cut off. Download the
installer first and then run it, as in step 1.

## Looking after it

```bash
curl -fsSL https://raw.githubusercontent.com/rhinopctec/RhinoMail/main/install.sh -o ~/rhinomail-install.sh
bash ~/rhinomail-install.sh        # update; keeps mail, passwords and settings
```

For more mailboxes and other daily tasks, see [Everyday tasks](../README.md#everyday-tasks).

**Careful when removing a tunnel route:** Cloudflare can delete the DNS record with the same name along with it. If you
moved `rhinomail-inbound` from one tunnel to another, do not delete the old route without checking the DNS record right
afterwards, or incoming mail stops.
