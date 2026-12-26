# UniFi OS Server VM – sikker opdatering

Community-scriptet (`unifi-os-server-vm`) har **ingen** update-funktion: det installerer kun én gang.
Opdatering sker derfor via den indbyggede updater i UniFi OS, og når den fejler, giver den kun
"UniFi OS Server Update Failed – please try again later" uden at sige hvorfor.

De her scripts erstatter den indbyggede updater. De virker både med **LXC-containeren**
(community-scriptet `unifi-os-server`, privileged CT) og med **VM**-udgaven. Host-scriptet finder selv ud af,
om ID'et er en container (`pct`) eller en VM (`qm` + guest agent).

| Fil | Kører på | Gør |
|---|---|---|
| `uos-host-update.sh` | Proxmox-hosten | snapshot → opdatering → sundhedstjek → **automatisk rollback** hvis det fejler |
| `uos-guest-update.sh` | inde i VM'en | selve opdateringen (den bliver kopieret ind automatisk via guest agent) |

**En typisk årsag:** du har uploadet dit eget TLS-certifikat, fx Let's Encrypt. Så kan `uosserver-service` ikke
forbinde til containeren på `127.0.0.1` (`invalid peer certificate: certificate not valid for name "127.0.0.1"`),
og update-anmodningen fra UI'et når aldrig frem til updateren. Scriptet kører installeren direkte, så det er ligegyldigt.

## Hvad den gør bedre end den indbyggede updater

- **Proxmox-snapshot før** opdatering og automatisk rollback ved fejl. De 2 nyeste `uos_*`-snapshots beholdes.
- **Tjekker SHA256** på installeren mod Ubiquitis API og genoptager afbrudte downloads.
- **Rydder plads først**: gamle podman-images, apt-cache, journal og efterladte installere. Disken er kun 32 GB, og gamle images fylder flere GB pr. version.
- **Tjekker diskplads og RAM**, før der installeres, og siger præcist hvad der mangler.
- **Synkroniserer uret** (forkert ur ødelægger TLS og apt).
- Opdaterer podman/uidmap/slirp4netns (`apt upgrade`) før installeren kører.
- **Sætter `uosserver-updater` på pause** mens den kører, så den indbyggede updater ikke kører samtidig.
- Kører som en systemd-unit inde i VM'en, så et SSH-brud eller en timeout ikke dræber installationen halvvejs.
- Venter på at web-UI'et på `:11443` svarer, og at den kørende version faktisk er den nye.

## Brug (på Proxmox-hosten)

```bash
cd /root
curl -fsSLO https://raw.githubusercontent.com/Tntdruid/unifi-os-server-updater/main/uos-host-update.sh
curl -fsSLO https://raw.githubusercontent.com/Tntdruid/unifi-os-server-updater/main/uos-guest-update.sh
chmod +x /root/uos-*.sh
apt install -y jq            # hvis den mangler

/root/uos-host-update.sh 105 --diagnose   # 105 = CT-/VM-ID. Viser HVORFOR den indbyggede update fejler
/root/uos-host-update.sh 105 --check      # installeret vs. nyeste version + certifikatets status
/root/uos-host-update.sh 105              # opdatér (snapshot + rollback)
```

Første gang kan scriptet måske ikke aflæse den installerede version. Så siger det det, og du kører med `--force`.
Derefter husker det versionen.

Andre flag: `--no-snapshot` (hvis storage ikke understøtter snapshots), `--no-rollback`, `--no-os-upgrade`,
`--keep N`, `--timeout MIN`.

### Let's Encrypt-certifikat (Cloudflare DNS)

```bash
/root/uos-host-update.sh 105 --setup-cert unifi.eksempel.dk [--email dig@eksempel.dk]
```

- Bruger certbot med DNS-challenge, så ingen porte skal åbnes. Scriptet spørger efter et Cloudflare API-token
  (skabelonen *Edit zone DNS*, begrænset til dit domæne) og gemmer det i containeren/VM'en, så kun root kan læse det.
  Når du fortsætter, accepterer du Let's Encrypts vilkår.
- Findes der allerede et certbot-certifikat til domænet, bruges det, og så skal der intet token til.
- En deploy-hook lægger automatisk hvert fornyet certifikat ind i UniFi OS, som så genstarter og er nede et par minutter.
- Scriptet tjekker, at UniFi OS bruger det nye certifikat, og lægger det gamle tilbage, hvis det ikke lykkes.
- `--check` og alle normale kørsler advarer, hvis certifikatet er udløbet, udløber inden for 14 dage eller er fornyet uden at være lagt ind.
- En gammel hook, der kalder `unifi-osserver-ssl-import`, slås fra, fordi den nye erstatter den.

### Automatisk hver søndag kl. 04 (valgfrit)

```bash
echo '0 4 * * 0 root /root/uos-host-update.sh 105 >> /var/log/uos-host-update.log 2>&1' > /etc/cron.d/uos-update
```

Overvej at slå auto-update fra i UniFi OS' egne indstillinger, så kun dette script opdaterer.

## Kun inde i VM'en (uden host-scriptet)

```bash
cp uos-guest-update.sh /usr/local/sbin/uos-guest-update && chmod +x /usr/local/sbin/uos-guest-update
uos-guest-update --diagnose
uos-guest-update --run     # kører i baggrunden og viser loggen; Ctrl+C stopper kun visningen
```

Uden host-scriptet tages der **ikke** et snapshot, så tag selv et i Proxmox først.
Loggen ligger i `/var/log/uos-update.log`.
