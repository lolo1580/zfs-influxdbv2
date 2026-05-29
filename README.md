# Proxmox ZFS vers InfluxDB v2

Petit collecteur POSIX `sh` pour exporter des métriques ZFS d'un hôte Proxmox VE vers InfluxDB v2 avec `curl` et le line protocol InfluxDB.

## Métriques

- Pools ZFS: health numérique, capacity %, fragmentation %, allocated bytes, free bytes.
- Vdevs: read/write/checksum errors quand `zpool status` expose le tableau.
- I/O ZFS: read/write bytes par seconde et read/write operations par seconde, par pool et vdev quand `zpool iostat` expose le détail.
- Scrub: état en tag, code numérique, erreurs, timestamp du dernier scrub quand détectable.
- ARC: size, c, c_max, hits, misses, hit ratio calculé par le script.
- Datasets: used, available, referenced, compressratio.

Le token InfluxDB est lu depuis `/etc/zfs-influx.env` et n'est pas écrit dans les logs.

## Prérequis

Installer les outils habituels disponibles sur Proxmox VE:

- `/bin/sh`
- `zfs`
- `zpool`
- `awk`
- `sed`
- `grep`
- `date`
- `curl`

Le script continue proprement si `zfs` ou `zpool` sont absents, mais aucune métrique ZFS correspondante ne sera envoyée.

## Installation

Depuis le répertoire du projet:

```sh
sudo install -m 0755 zfs-influx.sh /usr/local/sbin/zfs-influx.sh
sudo install -m 0600 zfs-influx.env.example /etc/zfs-influx.env
sudo nano /etc/zfs-influx.env
sudo install -m 0644 zfs-influx.service /etc/systemd/system/zfs-influx.service
sudo install -m 0644 zfs-influx.timer /etc/systemd/system/zfs-influx.timer
sudo systemctl daemon-reload
sudo systemctl enable --now zfs-influx.timer
```

## Installation manuelle

Si vous préférez créer les fichiers à la main sur le noeud Proxmox VE, utilisez les chemins suivants.

Créer le script:

```sh
sudo nano /usr/local/sbin/zfs-influx.sh
sudo chmod 0755 /usr/local/sbin/zfs-influx.sh
sudo chown root:root /usr/local/sbin/zfs-influx.sh
```

Copiez le contenu de `zfs-influx.sh` dans ce fichier.

Créer la configuration:

```sh
sudo nano /etc/zfs-influx.env
sudo chmod 0600 /etc/zfs-influx.env
sudo chown root:root /etc/zfs-influx.env
```

Exemple minimal:

```sh
INFLUX_URL=http://192.168.30.12:8086
INFLUX_ORG=homelab
INFLUX_BUCKET=zfs_pve
INFLUX_TOKEN=CHANGE_ME
HOSTNAME=pve
CURL_TIMEOUT=5
```

Créer le service systemd:

```sh
sudo nano /etc/systemd/system/zfs-influx.service
```

Contenu:

```ini
[Unit]
Description=Collect ZFS metrics and write them to InfluxDB v2
Documentation=man:systemd.service(5)
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/zfs-influx.sh
User=root
Group=root
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
```

Créer le timer systemd:

```sh
sudo nano /etc/systemd/system/zfs-influx.timer
```

Contenu:

```ini
[Unit]
Description=Run ZFS InfluxDB collector every 10 seconds
Documentation=man:systemd.timer(5)

[Timer]
OnBootSec=30s
OnUnitActiveSec=10s
AccuracySec=1s
Unit=zfs-influx.service

[Install]
WantedBy=timers.target
```

Activer le timer:

```sh
sudo systemctl daemon-reload
sudo systemctl enable --now zfs-influx.timer
```

Configuration par défaut:

```sh
INFLUX_URL=http://192.168.30.12:8086
INFLUX_ORG=homelab
INFLUX_BUCKET=zfs_pve
INFLUX_TOKEN=CHANGE_ME
HOSTNAME=pve
CURL_TIMEOUT=5
```

Remplacez `INFLUX_TOKEN=CHANGE_ME` par un token InfluxDB v2 ayant le droit d'écriture sur le bucket `zfs_pve`.

## Sécurité

Le fichier `/etc/zfs-influx.env` contient le token InfluxDB. Gardez-le lisible uniquement par root:

```sh
sudo chmod 600 /etc/zfs-influx.env
sudo chown root:root /etc/zfs-influx.env
```

Le service systemd est `oneshot`, lancé par un timer toutes les 10 secondes. Il utilise `PrivateTmp=true`, `ProtectSystem=full`, `ProtectHome=true` et ne journalise pas le token.

## Tests

Lancer une collecte manuelle:

```sh
sudo /usr/local/sbin/zfs-influx.sh
```

Vérifier le timer:

```sh
systemctl status zfs-influx.timer
```

Consulter les derniers journaux du service:

```sh
journalctl -u zfs-influx.service -n 50 --no-pager
```

Si le fichier `/etc/zfs-influx.env` manque, le script sort proprement avec un message explicite.

## Dépannage

Si `sudo /usr/local/sbin/zfs-influx.sh` retourne `command not found` ou si systemd journalise `status=203/EXEC`, le script est absent, non exécutable, ou un répertoire du chemin bloque l'exécution.

Arrêter le timer pendant le diagnostic:

```sh
sudo systemctl stop zfs-influx.timer
```

Vérifier le fichier et les permissions du chemin:

```sh
ls -ld /usr /usr/local /usr/local/sbin
ls -l /usr/local/sbin/zfs-influx.sh
file /usr/local/sbin/zfs-influx.sh
head -n 1 /usr/local/sbin/zfs-influx.sh
```

Corriger l'installation depuis le répertoire du projet:

```sh
sudo install -m 0755 zfs-influx.sh /usr/local/sbin/zfs-influx.sh
sudo chown root:root /usr/local/sbin/zfs-influx.sh
sudo chmod 0755 /usr/local /usr/local/sbin
```

Valider puis relancer:

```sh
sudo sh -n /usr/local/sbin/zfs-influx.sh
sudo /usr/local/sbin/zfs-influx.sh
sudo systemctl reset-failed zfs-influx.service
sudo systemctl start zfs-influx.service
sudo systemctl start zfs-influx.timer
journalctl -u zfs-influx.service -n 50 --no-pager
```

## Grafana

Importez le dashboard JSON:

```text
grafana/zfs-pve-influxdb-dashboard.json
```

Dans Grafana:

1. Aller dans **Dashboards**.
2. Cliquer sur **New** puis **Import**.
3. Importer `grafana/zfs-pve-influxdb-dashboard.json`.
4. Choisir la datasource InfluxDB v2.

Le dashboard s'appelle **Proxmox ZFS - InfluxDB** et utilise les variables `datasource`, `host` et `pool`.

## Line Protocol

Le script écrit en une seule requête HTTP POST vers:

```text
${INFLUX_URL}/api/v2/write?org=${INFLUX_ORG}&bucket=${INFLUX_BUCKET}&precision=s
```

Les tags InfluxDB `host`, `pool`, `dataset`, `vdev`, `health_text` et `state` sont échappés pour les espaces, virgules et signes égal.
