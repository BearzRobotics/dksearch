# A question-and-answer server for your own documents

This guide sets up dksearch on **AlmaLinux 9** so that the staff of a library (or an office, or a firm) can ask
questions about the organisation's own PDF files and see exactly which page each part of an answer came from.

Everything runs on your server. No document, question or answer is sent anywhere else.

You need to be comfortable typing commands as `root` (or with `sudo`). You do not need to know Zig or Python.


## Contents

1. [How it works](#1-how-it-works)
2. [What the server needs](#2-what-the-server-needs)
3. [Install the system packages](#3-install-the-system-packages)
4. [Build and install dksearch](#4-build-and-install-dksearch)
5. [Create the user and folders](#5-create-the-user-and-folders)
6. [Install Ollama and a model](#6-install-ollama-and-a-model)
7. [Install the PDF converter](#7-install-the-pdf-converter)
8. [Convert your documents](#8-convert-your-documents)
9. [Configure dksearch](#9-configure-dksearch)
10. [Import and start](#10-import-and-start)
11. [Let staff reach it over HTTPS](#11-let-staff-reach-it-over-https)
12. [Give staff access](#12-give-staff-access)
13. [Adding documents later](#13-adding-documents-later)
14. [Backups and updates](#14-backups-and-updates)
15. [How far to trust an answer](#15-how-far-to-trust-an-answer)
16. [When something goes wrong](#16-when-something-goes-wrong)
17. [What was tested](#17-what-was-tested)


## 1. How it works

A PDF is made for printing, not for searching. So the system works in two steps.

First, a converter reads each PDF and writes a plain text file (Markdown) with the same name. It keeps track of where
every page begins. If a PDF is a scan (only pictures of pages), the text is read from the pictures first.

Second, dksearch indexes those text files. When somebody asks a question, dksearch finds the passages that best match
it and hands only those passages to an AI model running on the same server. The model writes an answer and marks each
statement with the passage it used. The reader can open those passages, see a picture of the page, and open the PDF.

    PDFs  ──►  converter  ──►  Markdown  ──►  dksearch index
                                                   │
                   question  ──►  matching passages┘  ──►  AI model  ──►  answer with sources

This is often called **RAG** (retrieval-augmented generation). The important part is that the model answers from your
documents, and that you can check it.


## 2. What the server needs

**Memory.** 16 GB is a sensible minimum. Converting large books and running the model both need a lot of it.

**A graphics card** is not required, but it makes a very large difference. Without one, converting is slow and an
answer can take several minutes. With a modern card of 12 GB or more, answers take seconds. If you are buying a
server for this, this is where the money is best spent.

**Disk.** Keep the PDFs, and allow for the text files and the index on top of them. As a guide from one real library:

| What | Measured size |
|---|---|
| Markdown made from about 1,400 books, with their pictures | 4.4 GB |
| dksearch's databases for about 3,300 converted documents | 650 MB |

**Time.** The first conversion of a large collection can take days or weeks. It runs in the background, can be
stopped and started, and documents become searchable as you import what is finished.


## 3. Install the system packages

    sudo dnf install -y epel-release
    sudo dnf install -y git tar xz nginx firewalld policycoreutils-python-utils \
        python3.11 poppler-utils ghostscript words \
        tesseract tesseract-langpack-eng

What these are for:

- **python3.11** runs the converter. The Python that comes with AlmaLinux 9 is too old for it.
- **poppler-utils** reads PDFs and draws the page pictures shown beside an answer.
- **tesseract** reads scanned pages. Add `tesseract-langpack-XXX` for other languages.
- **ghostscript** is needed by the tool that runs Tesseract over a whole PDF.
- **words** is an English word list. The converter uses it to notice when a book was read badly.
- **nginx** provides HTTPS.


## 4. Build and install dksearch

dksearch is written in [Zig](https://ziglang.org). Download the exact version it needs, 0.17.1:

    cd /opt
    sudo curl -fsSLO https://ziglang.org/download/0.17.1/zig-x86_64-linux-0.17.1.tar.xz
    sudo tar xf zig-x86_64-linux-0.17.1.tar.xz

Put the dksearch source code on the server, for example in `/opt/dksearch-src`. Then build and install it:

    cd /opt/dksearch-src
    sudo /opt/zig-x86_64-linux-0.17.1/zig build -Doptimize=ReleaseSafe
    sudo install -m 0755 zig-out/bin/dksearch /usr/local/bin/dksearch

The build takes a few minutes. Nothing else is downloaded: the libraries dksearch needs are part of its source.

Check that it runs:

    dksearch --help


## 5. Create the user and folders

The server runs as its own user, which cannot log in and can only write where it must.

    sudo useradd --system --home-dir /var/lib/dksearch --create-home --shell /sbin/nologin dksearch

    sudo install -d -o root     -g dksearch -m 0750 /etc/dksearch
    sudo install -d -o dksearch -g dksearch -m 0750 /srv/library
    sudo install -d -o dksearch -g dksearch -m 0750 /srv/library/pdf
    sudo install -d -o dksearch -g dksearch -m 0750 /srv/library/markdown

| Folder | What goes in it |
|---|---|
| `/srv/library/pdf` | Your PDF files. Subfolders are fine, and help people find things. |
| `/srv/library/markdown` | The text files the converter makes. You do not edit these. |
| `/var/lib/dksearch` | dksearch's databases, and the converter's downloaded models. |
| `/etc/dksearch` | The configuration file. |

Copy your PDFs in, then make sure the `dksearch` user can read them:

    sudo cp -r /path/to/your/documents/. /srv/library/pdf/
    sudo chown -R dksearch:dksearch /srv/library/pdf


## 6. Install Ollama and a model

[Ollama](https://ollama.com) is the program that runs the AI model. Its installer sets it up as a service:

    curl -fsSL https://ollama.com/install.sh | sh

Read the script first if your organisation requires it. If you have a graphics card, install its driver before this,
so that Ollama finds it.

Then download a model:

    ollama pull gemma4:12b

This is the model the guide was written with, and it ran well on a 12 GB graphics card. On a server without one, try
a smaller model such as `llama3.2:3b`. It is much faster, and noticeably less careful.

**Search by meaning.** A second, small model lets a question find a passage that uses different words. Somebody asks
"can my boss fire me for jury duty?", and the policy says "an employer shall not discharge a juror". Without this
model the passage is likely to be missed, so set it up:

    ollama pull nomic-embed-text

The settings for it are already in the example configuration (step 9), and step 10 shows how to prepare the documents.


## 7. Install the PDF converter

The converter uses [Docling](https://github.com/docling-project/docling). It goes into its own Python environment, so
that it does not interfere with anything else on the server.

    sudo python3.11 -m venv /opt/dksearch-convert
    sudo /opt/dksearch-convert/bin/pip install --upgrade pip

Next install PyTorch. **Without a graphics card**, use the small processor-only build:

    sudo /opt/dksearch-convert/bin/pip install torch torchvision \
        --index-url https://download.pytorch.org/whl/cpu

With a graphics card, pick the command for your card at [pytorch.org](https://pytorch.org/get-started/locally/).

Then install the rest, and copy the converter scripts into place:

    sudo /opt/dksearch-convert/bin/pip install -r /opt/dksearch-src/contrib/rag/requirements.txt
    sudo install -d /usr/local/lib/dksearch-rag
    sudo install -m 0644 /opt/dksearch-src/contrib/rag/*.py /usr/local/lib/dksearch-rag/

The first time Docling runs it downloads its own layout models, a few hundred megabytes, into
`/var/lib/dksearch/.cache`. The server needs internet access for that first run only.


## 8. Convert your documents

Try a few pages of each book first. This shows quickly whether everything is installed:

    sudo -u dksearch env PATH=/opt/dksearch-convert/bin:/usr/bin \
        python -I /usr/local/lib/dksearch-rag/convert.py \
        /srv/library/pdf /tmp/trial --skip-scanned --pages 3

The first run also downloads Docling's models, so it takes longer than later ones. A warning about
"unauthenticated requests to the HF Hub" is harmless.

Look at one of the `.md` files under `/tmp/trial`. If the text reads well, run the real conversion.

There are two passes. The first takes the PDFs that already contain text, which is fast. The second takes the scans,
which is much slower:

    sudo -u dksearch env PATH=/opt/dksearch-convert/bin:/usr/bin \
        python -I /usr/local/lib/dksearch-rag/convert.py \
        /srv/library/pdf /srv/library/markdown --skip-scanned

    sudo -u dksearch env PATH=/opt/dksearch-convert/bin:/usr/bin \
        python -I /usr/local/lib/dksearch-rag/convert.py \
        /srv/library/pdf /srv/library/markdown --only-scanned

A large collection will outlast your login session. Section 13 shows how to run the same thing as a system service,
which you can also use for the very first conversion.

You can stop the converter at any time. When you start it again, it skips every book that is already done.

### What the log tells you

Each book gets one line in `/srv/library/markdown/convert.log` (or `convert-scanned.log`). The first word is what
happened:

| Word | Meaning | What to do |
|---|---|---|
| `ok` | Converted. | Nothing. |
| `partial_success` | Converted, but some pages could not be read. | Check the book if it matters. |
| `scanned` | A scan, left for the second pass. | Run with `--only-scanned`. |
| `held-old` | Printed before 1850. Old type is read badly, so it was not saved. | See below. |
| `held-rough` | The text came out too garbled to be useful. | See below. |
| `failed` | An error. The reason is on the same line. | It is tried again on the next run. |
| `crashed` | The converter died on this book, often for lack of memory. | Delete the line to try again. |

**Held books** can be read by an AI model that looks at the page pictures. It is slow and needs a graphics card, and
it can write a believable but wrong word, so check quotations against the page:

    sudo -u dksearch env PATH=/opt/dksearch-convert/bin:/usr/bin \
        python -I /usr/local/lib/dksearch-rag/vision.py \
        /srv/library/pdf /srv/library/markdown


## 9. Configure dksearch

Start from the example that comes with the source. Every setting in it is explained where it appears.

    sudo install -m 0640 -g dksearch \
        /opt/dksearch-src/docs/deploy/rag.toml.example /etc/dksearch/dksearch.toml
    sudo nano /etc/dksearch/dksearch.toml

Things you are likely to change:

- **`model`** under `[answers]`, to the one you downloaded.
- **`name`** and **`footer`** under `[branding]`. You can also set a logo and colours.
- **`anonymous_collections`** under `[access]`. Read [section 12](#12-give-staff-access) before changing it.

If you chose not to download `nomic-embed-text`, delete the `[embeddings]` block.

Then check the file. Do this after every change; it says what is wrong and on which line:

    sudo -u dksearch dksearch check-config /etc/dksearch/dksearch.toml


## 10. Import and start

Importing reads the Markdown files into the search index:

    sudo -u dksearch dksearch import --config /etc/dksearch/dksearch.toml documents

It prints how many documents were added, and how many were skipped and why.

Then prepare search by meaning. This works through every document once, and can be stopped and run again:

    sudo -u dksearch dksearch embed --config /etc/dksearch/dksearch.toml

With a graphics card this is quick. On a processor alone, expect hours for a large library.

Now install the service, so that dksearch starts with the server:

    sudo cp /opt/dksearch-src/docs/deploy/dksearch.service /etc/systemd/system/
    sudo systemctl edit dksearch

In the editor that opens, tell the sandbox that the service may read your documents:

    [Service]
    ReadOnlyPaths=/srv/library

Save, then start it:

    sudo systemctl daemon-reload
    sudo systemctl enable --now dksearch
    sudo systemctl status dksearch

If the status says `active (running)`, this should print a short JSON reply:

    curl -s http://127.0.0.1:8080/api/v1/health


## 11. Let staff reach it over HTTPS

dksearch listens only on the server itself. nginx receives requests from the network and passes them on.

**A certificate.** Ask your IT department for one for the server's name. For a trial you can make your own, which
browsers will warn about:

    sudo openssl req -x509 -newkey rsa:4096 -nodes -days 365 \
        -subj "/CN=search.library.example" \
        -keyout /etc/pki/tls/private/dksearch.key \
        -out /etc/pki/tls/certs/dksearch.crt

**nginx.** Create `/etc/nginx/conf.d/dksearch.conf` with the following. Change `search.library.example` to your
server's name.

    server {
        listen 443 ssl;
        server_name search.library.example;

        ssl_certificate     /etc/pki/tls/certs/dksearch.crt;
        ssl_certificate_key /etc/pki/tls/private/dksearch.key;

        location / {
            proxy_pass http://127.0.0.1:8080;
            proxy_set_header Host $host;

            # A written answer can take minutes on a server without a
            # graphics card. nginx would otherwise give up after one.
            proxy_read_timeout 900s;
        }
    }

**SELinux** stops nginx from connecting to other programs unless you allow it. Do not turn SELinux off; allow this
one thing:

    sudo setsebool -P httpd_can_network_connect 1

**The firewall** needs HTTPS open:

    sudo systemctl enable --now firewalld
    sudo firewall-cmd --permanent --add-service=https
    sudo firewall-cmd --reload

Then start nginx:

    sudo nginx -t
    sudo systemctl enable --now nginx

Staff can now open `https://search.library.example/`.


## 12. Give staff access

With the example configuration, a visitor who has not logged in finds nothing. That is deliberate: the sources panel
and the "open the PDF" link show your files to whoever can search them.

**A key for staff.** This prints a key that starts with `dkk_`. It is shown once, so copy it somewhere safe:

    sudo -u dksearch dksearch api-key add staff --collection library \
        --config /etc/dksearch/dksearch.toml
    sudo systemctl restart dksearch

Staff press **Login** on the search page and paste the key. Their browser remembers it for 30 days. To shut a key
out, remove it with `dksearch api-key remove staff`. Making one key per person or per desk lets you remove one without
disturbing the others.

**A password for the administrator:**

    sudo -u dksearch dksearch owner-password --config /etc/dksearch/dksearch.toml

**The administration pages** show imports, settings and models. Set a password for them:

    sudo -u dksearch dksearch admin-password --config /etc/dksearch/dksearch.toml
    sudo systemctl restart dksearch

They are reachable only from the server itself. From your own computer, open a tunnel and leave it running:

    ssh -L 8081:127.0.0.1:8081 you@search.library.example

Then visit `http://127.0.0.1:8081/` in your browser.

**Open to the whole network instead?** If anyone who can reach the server may read every document, set
`anonymous_collections = ["library"]` and restart. Nobody then needs to log in.

### Asking a question

On the search page, type a question and press **Chat**, in the row with Images and Video. Under the answer,
**Check the sources** opens a panel with each passage used, its page, a picture of that page, and a link to the PDF.
Follow-up questions work: ask the next one in the box at the bottom.


## 13. Adding documents later

Put new PDFs in `/srv/library/pdf`, then convert and import. A service can do this every night.

Create `/etc/systemd/system/dksearch-library.service`:

    [Unit]
    Description=Convert new PDFs and add them to dksearch

    [Service]
    Type=oneshot
    User=dksearch
    Group=dksearch
    Environment=PATH=/opt/dksearch-convert/bin:/usr/local/bin:/usr/bin
    Nice=10
    # The first run over a large collection can take days.
    TimeoutStartSec=infinity

    ExecStart=/opt/dksearch-convert/bin/python -I /usr/local/lib/dksearch-rag/convert.py /srv/library/pdf /srv/library/markdown --skip-scanned
    ExecStart=/usr/local/bin/dksearch import --config /etc/dksearch/dksearch.toml documents
    ExecStart=/opt/dksearch-convert/bin/python -I /usr/local/lib/dksearch-rag/convert.py /srv/library/pdf /srv/library/markdown --only-scanned
    ExecStart=/usr/local/bin/dksearch import --config /etc/dksearch/dksearch.toml documents
    ExecStart=/usr/local/bin/dksearch embed --config /etc/dksearch/dksearch.toml

And `/etc/systemd/system/dksearch-library.timer`:

    [Unit]
    Description=Look for new PDFs every night

    [Timer]
    OnCalendar=*-*-* 01:00:00
    Persistent=true

    [Install]
    WantedBy=timers.target

Turn it on. The second command also starts a run now, without waiting for the night:

    sudo systemctl daemon-reload
    sudo systemctl enable --now dksearch-library.timer
    sudo systemctl start --no-block dksearch-library.service

Watch it with:

    journalctl -u dksearch-library -f

**Replacing a document.** The converter skips a PDF that already has a text file, so delete the old `.md` file when
you replace a PDF with a newer version.

**Removing a document.** Delete both the PDF and the `.md` file, then run:

    sudo -u dksearch dksearch import --config /etc/dksearch/dksearch.toml --prune documents


## 14. Backups and updates

**Back up** the PDFs and the Markdown folder, since the Markdown took a long time to make. Back up
`/etc/dksearch`, which holds your settings. For dksearch's own databases, use its backup command, which is safe while
the server is running:

    sudo install -d -o dksearch -g dksearch -m 0700 /var/backups/dksearch
    sudo -u dksearch dksearch backup --config /etc/dksearch/dksearch.toml /var/backups/dksearch

[The deployment notes](../deploy/README.md#backups) describe restoring, and a timer for regular backups.

**Update dksearch** by building the new source as in section 4, then:

    sudo systemctl stop dksearch
    sudo install -m 0755 zig-out/bin/dksearch /usr/local/bin/dksearch
    sudo systemctl start dksearch


## 15. How far to trust an answer

Tell your staff this plainly, because a well-written answer looks more certain than it is.

- **The model can be wrong.** It can misread a passage, or join two passages in a way neither of them supports.
- **It only sees a few passages.** Something elsewhere in your documents may change the picture, and the model will
  not know.
- **It does not know what is out of date.** If an old policy and a new one are both in the folder, it may quote either.
  Remove superseded documents, or keep them in a clearly named folder and source.
- **Scanned pages contain reading mistakes**, especially in figures, names and old type.

The rule to give people: **before relying on an answer, open its sources and read them.** That is what the panel is
for.


## 16. When something goes wrong

**Read the logs first.** For the server:

    journalctl -u dksearch -n 50

For the conversion:

    journalctl -u dksearch-library -n 50

| What you see | Likely cause and fix |
|---|---|
| The page says nothing was found | You are not logged in (section 12), or nothing has been imported (section 10). |
| Answers miss things that are in your documents | Run `dksearch embed` (section 10), and ask in a full sentence. |
| There is no Chat button | `[answers] enabled` is not `true`, or you are not logged in. |
| "model_unavailable" or no answer | Ollama is not running (`systemctl status ollama`), or the model named in the configuration was not downloaded (`ollama list`). |
| nginx shows "502 Bad Gateway" | dksearch is not running, or SELinux is blocking nginx (section 11). |
| nginx shows "504 Gateway Time-out" | The answer took longer than `proxy_read_timeout`. Use a smaller model. |
| No page pictures beside an answer | `pdf_dir` is wrong, or the PDF is not at the same place and name as the text file. |
| "Open the PDF" does nothing for a huge book | Files over 64 MiB are not served. |
| Many `crashed` lines | Not enough memory. Close other programs, or add memory. |


## 17. What was tested

Steps 3, 4, 7 and 8 and the import and search in step 10 were run in a clean AlmaLinux 9.9 container, on two small
PDFs (one with text, one scanned). Without a graphics card, the 27-page text PDF took about two minutes (including
the first download of Docling's models) and 3 scanned pages took 19 seconds. Written answers were not tested there.

The parts a container cannot show were **not** tested on AlmaLinux: the systemd services, SELinux, the firewall,
nginx, and installing Ollama. Go through them on a test server before you depend on them, and check each command's
output as you go.

The sizes in section 2 and the graphics-card experience come from a different Linux system.
