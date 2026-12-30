# Document server, editing and remote access

The settings these refer to are in the manual, `docs/manpages/dksearch.1.md`.

# SETTING UP A DOCUMENT SERVER

You install and run the document server; dksearch only connects to it, and the administration interface never runs Docker. These are the steps for OnlyOffice Docs in Docker on the same machine as dksearch. The image `ghcr.io/euro-office/documentserver` takes the same settings as `onlyoffice/documentserver`.

**1. A secret, and the server.** The secret stops others using your document server. Publish it to this machine only (`127.0.0.1`), and let it fetch from private addresses, which is where your dksearch is:

    umask 077
    openssl rand -hex 32 > ~/onlyoffice.jwt
    sudo docker run -d --name documentserver --restart unless-stopped \
      -p 127.0.0.1:8000:80 \
      -e JWT_SECRET="$(cat ~/onlyoffice.jwt)" \
      -e ALLOW_PRIVATE_IP_ADDRESS=true \
      --add-host host.docker.internal:host-gateway \
      onlyoffice/documentserver

It takes a minute or two to start; `curl http://127.0.0.1:8000/healthcheck` then says `true`. Anyone who may run `docker` on this machine can read the secret from the container.

**2. Let it reach dksearch.** From inside the container `127.0.0.1` is the container, so dksearch must listen where the container can reach it. With the command above that is the Docker bridge, normally `172.17.0.1`. Either set `[server] address = "172.17.0.1"` (this machine and its containers only; you then open dksearch at that address), or `"0.0.0.0"` (every interface, so allow the port in your firewall only where you want it).

**3. Tell dksearch.** On the **Settings** page, under **Document server**: kind *onlyoffice*, its address `http://127.0.0.1:8000`, this dksearch as the server reaches it `http://host.docker.internal:8080` (with your port), and the secret from `~/onlyoffice.jwt`. Save, restart dksearch, and press **Test the connection**. The source whose files you want to open needs `serve_originals = true`. The browser must reach the document server at the address given, so to use it from another computer publish it on that interface instead of `127.0.0.1` and give that address.

**Start on boot.** `--restart unless-stopped` starts the container whenever Docker starts. Have Docker start:

    sudo systemctl enable --now docker.service containerd.service    # systemd
    sudo dinitctl enable docker                                       # dinit

**Updating.** The server keeps nothing of yours, so replace it:

    sudo docker pull onlyoffice/documentserver
    sudo docker stop documentserver && sudo docker rm documentserver

then run the command of step 1 again (with the same secret file).

**Reading the secret a container has.** One started with `JWT_SECRET`:

    sudo docker inspect documentserver --format '{{range .Config.Env}}{{println .}}{{end}}' | grep '^JWT_SECRET='

One started without it makes its own: look for `services.CoAuthoring.secret` in `local.json` under `/etc/onlyoffice/documentserver/` (or `/etc/euro-office/documentserver/`) inside the container.

**When the test fails.**

- *Does not reach the document server:* it is still starting, or stopped (`sudo docker ps -a`, `sudo docker logs documentserver`), or the port differs from the one published.
- *Does not accept the secret:* the two secrets differ. Paste the server's and save again.
- *Never asked for the file:* dksearch listens only on `127.0.0.1`; a firewall blocks the Docker bridge; `ALLOW_PRIVATE_IP_ADDRESS` is not `true`; or the address given for dksearch is wrong.

**Collabora** instead: kind *collabora*, no secret, and

    sudo docker run -d --name collabora --restart unless-stopped \
      -p 127.0.0.1:9980:9980 \
      -e aliasgroup1=http://host.docker.internal:8080 \
      -e 'extra_params=--o:ssl.enable=false --o:net.frame_ancestors=127.0.0.1:8080' \
      --add-host host.docker.internal:host-gateway \
      collabora/code

`aliasgroup1` is dksearch as Collabora reaches it (`public_url`). `net.frame_ancestors` is dksearch as your **browser** reaches it: the writing page holds the editor in a frame, and Collabora refuses a page not named there. Add `-e username=admin -e password=…` for Collabora's own administration page, which dksearch does not use. The test only checks that dksearch reaches it.

# EDITING A DRAWING IN THE BROWSER

The owner and admins can edit a copy of a project's SVG, PNG or JPEG in Inkscape run by LinuxServer's container,
which shows a desktop in the browser. dksearch and the container share a folder. **Edit a copy** puts a copy there,
**Bring it back** adds what you saved as a new file named `edited ...`, and the original is never written.

Set it up under **Settings**, *Drawing editor*, or in the configuration file:

    [editor]
    url = "https://127.0.0.1:3001"
    # folder = "..."        # default: editing/ in the data directory

Open the settings page before starting the container: it makes the shared folder, which Docker would otherwise make
owned by root. The page shows the `docker run` command. The container's desktop includes a terminal with full rights inside
the container, and everything in the shared folder is open to anyone who can use it: give it a password, keep it to
your machine or home network, and never put it on the internet. Run it with the same user id as dksearch. dksearch
does not take the word of what is in the folder: a link or anything but a plain file is not read.

### A fuller editor image

LinuxServer's image may carry an older Inkscape and few fonts. `contrib/inkscape-editor/Dockerfile` builds one with
Inkscape 1.4.4, what its extensions call, and many fonts (about 6 GB; building it downloads several GB and needs no
change to dksearch):

    docker build -t dksearch-inkscape:1.4.4 contrib/inkscape-editor

Use that name in place of the image in the `docker run` command. To have your own fonts, add
`-v "$HOME/.local/share/fonts:/usr/share/fonts/yours:ro"`; without them a drawing that uses them is shown with others.
The image is yours to rebuild for updates.

# EDITING WITH YOUR OWN PROGRAMS

You can edit working copies on your own computer, with its programs, fonts and graphics card. No container is needed.

**1. Turn it on.** **Settings**, *Editing files*: tick *Offer Edit a copy with no browser editor* and save, then
restart. The folder is `editing/` in the data directory unless you name another. In the file it is:

    [editor]
    folder = "/srv/dksearch/data/editing"

**2. Share the folder with Samba** on the dksearch machine, adding to `/etc/samba/smb.conf`:

    [dksearch-editing]
       path = /srv/dksearch/data/editing
       valid users = YOURNAME
       force user = DKSEARCHUSER
       read only = no

`DKSEARCHUSER` is the user dksearch runs as, so that what you save it can read. Then:

    sudo smbpasswd -a YOURNAME
    sudo systemctl reload smbd

Each folder above the shared one must let that user in.

**3. Connect.** Windows: `\\SERVER\dksearch-editing` in File Explorer. Ubuntu and other desktops:
`smb://SERVER/dksearch-editing` in the file manager.

**4. Edit.** On a project file's page press **Edit a copy**, open the copy from the share, save under the same name,
and press **Bring it back**. It becomes a new file; the original is never written.

Anyone who can open the share can change the working copies, so name who may.

# REACHING DKSEARCH AWAY FROM HOME

Do not forward the administration port (8081 unless changed), Samba (445) or a browser editor (3001) from your router.
The administration interface has no TLS of its own and listens on `127.0.0.1` for that reason.

**A VPN (recommended).** WireGuard, or a service built on it such as Tailscale, puts your laptop on your home network.
Samba then works as at home. For the administration interface and search, either set `[admin] address` and `[server]
address` to the machine's VPN address, or keep them on `127.0.0.1` and use the tunnel below over the VPN.

**An SSH tunnel.** If the machine runs an SSH server:

    ssh -N -L 8081:127.0.0.1:8081 -L 8080:127.0.0.1:8080 you@SERVER

Then open `http://127.0.0.1:8081` on the laptop. The second `-L` is the public side (use your own ports), so that the
administration interface's link to the search page works. Nothing in dksearch changes.

**A reverse proxy with HTTPS** also works; set `[admin] cookie_secure = true`. It puts the sign-in page in front of
the whole internet, so prefer one of the above for administration.

