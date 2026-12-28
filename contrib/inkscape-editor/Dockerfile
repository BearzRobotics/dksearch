# Inkscape 1.4.4 in the browser: LinuxServer's Ubuntu desktop, Inkscape from its project's own Ubuntu packages (with
# everything it recommends and suggests, the helpers its extensions call, and many fonts), and the start-up files of
# LinuxServer's Inkscape image. Fonts of your own: mount their folder at /usr/share/fonts/yours, read-only.
FROM lscr.io/linuxserver/baseimage-selkies:ubuntunoble
ENV TITLE=Inkscape PIXELFLUX_WAYLAND=true
RUN apt-get update \
 && apt-get install -y software-properties-common \
 && add-apt-repository -y ppa:inkscape.dev/stable \
 && apt-get install -y 'inkscape=1:1.4.4*' \
    librsvg2-common adwaita-icon-theme \
    python3-lxml python3-numpy python3-cssselect python3-tinycss2 python3-scour scour python3-pil python3-serial \
    python3-packaging python3-requests python3-gi python3-zstandard \
    dia ruby libsvg-perl libxml-xql-perl fig2dev pstoedit ghostscript imagemagick potrace libwmf-bin \
    texlive-latex-base texlive-latex-recommended texlive-fonts-recommended \
    fonts-dejavu fonts-liberation fonts-ebgaramond fonts-ebgaramond-extra fonts-urw-base35 fonts-texgyre \
    fonts-cardo fonts-junicode fonts-sil-gentiumplus fonts-crosextra-carlito fonts-crosextra-caladea \
    fonts-noto-core fonts-noto-extra fonts-noto-cjk fonts-noto-color-emoji fonts-freefont-ttf fonts-linuxlibertine \
 && apt-get clean && rm -rf /var/lib/apt/lists/*
COPY --from=lscr.io/linuxserver/inkscape:latest /defaults/autostart /defaults/autostart_wayland /defaults/menu.xml /defaults/menu_wayland.xml /defaults/preferences.xml /defaults/
