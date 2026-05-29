#!/bin/sh
set -eu

ENV_FILE=/etc/zfs-influx.env

log() {
	printf '%s\n' "zfs-influx: $*" >&2
}

have_cmd() {
	command -v "$1" >/dev/null 2>&1
}

escape_tag() {
	printf '%s' "$1" | sed 's/\\/\\\\/g; s/ /\\ /g; s/,/\\,/g; s/=/\\=/g'
}

num_or_zero() {
	case "$1" in
		''|*[!0-9]*)
			printf '0'
			;;
		*)
			printf '%s' "$1"
			;;
	esac
}

percent_or_zero() {
	printf '%s' "$1" | sed 's/%$//; s/^-$/0/' | awk '
		$1 ~ /^[-+]?[0-9]+([.][0-9]+)?$/ { print $1; found=1 }
		END { if (!found) print 0 }
	'
}

ratio_or_zero() {
	printf '%s' "$1" | sed 's/x$//; s/^-$/0/' | awk '
		$1 ~ /^[-+]?[0-9]+([.][0-9]+)?$/ { print $1; found=1 }
		END { if (!found) print 0 }
	'
}

field_i() {
	printf '%s=%si' "$1" "$(num_or_zero "$2")"
}

append_line() {
	printf '%s\n' "$1" >> "$TMP_FILE"
}

if [ ! -r "$ENV_FILE" ]; then
	log "configuration file missing or unreadable: $ENV_FILE"
	exit 0
fi

# shellcheck disable=SC1090
. "$ENV_FILE"

: "${INFLUX_URL:?INFLUX_URL is required in /etc/zfs-influx.env}"
: "${INFLUX_ORG:?INFLUX_ORG is required in /etc/zfs-influx.env}"
: "${INFLUX_BUCKET:?INFLUX_BUCKET is required in /etc/zfs-influx.env}"
: "${INFLUX_TOKEN:?INFLUX_TOKEN is required in /etc/zfs-influx.env}"
# HOSTNAME is loaded from /etc/zfs-influx.env; it is not a shell builtin here.
# shellcheck disable=SC3028
: "${HOSTNAME:?HOSTNAME is required in /etc/zfs-influx.env}"
CURL_TIMEOUT=${CURL_TIMEOUT:-5}

if ! have_cmd curl; then
	log "curl is not installed"
	exit 1
fi

TMP_FILE=$(mktemp "${TMPDIR:-/tmp}/zfs-influx.XXXXXX")
trap 'rm -f "$TMP_FILE"' EXIT HUP INT TERM

TS=$(date +%s)
# shellcheck disable=SC3028
HOST_TAG=$(escape_tag "$HOSTNAME")

collect_pools() {
	if ! have_cmd zpool; then
		log "zpool command not found, skipping pool and vdev metrics"
		return 0
	fi

	zpool list -Hp -o name,health,capacity,fragmentation,alloc,free 2>/dev/null |
	while IFS='	' read -r pool health capacity fragmentation allocated free; do
		[ -n "$pool" ] || continue

		pool_tag=$(escape_tag "$pool")
		health_tag=$(escape_tag "$health")
		if [ "$health" = "ONLINE" ]; then
			health_value=1
		else
			health_value=0
		fi

		append_line "zfs_pool,host=$HOST_TAG,pool=$pool_tag,health_text=$health_tag health=$(field_i v "$health_value" | sed 's/^v=//'),capacity_percent=$(percent_or_zero "$capacity"),fragmentation_percent=$(percent_or_zero "$fragmentation"),allocated_bytes=$(field_i v "$allocated" | sed 's/^v=//'),free_bytes=$(field_i v "$free" | sed 's/^v=//') $TS"

		status=$(zpool status "$pool" 2>/dev/null || true)
		scan_line=$(printf '%s\n' "$status" | awk '/^[[:space:]]*scan:/ { sub(/^[[:space:]]*scan:[[:space:]]*/, ""); print; exit }')
		state=unknown
		state_code=0
		case "$scan_line" in
			'')
				state=unknown
				state_code=0
				;;
			*'none requested'*)
				state=none
				state_code=0
				;;
			*'scrub in progress'*|*'scrub started'*)
				state=in_progress
				state_code=1
				;;
			*'scrub repaired'*|*'scrub canceled'*)
				state=finished
				state_code=2
				;;
			*)
				state=other
				state_code=3
				;;
		esac
		scrub_errors=$(printf '%s' "$scan_line" | sed -n 's/.*with \([0-9][0-9]*\) errors.*/\1/p')
		[ -n "$scrub_errors" ] || scrub_errors=0
		last_scrub=0
		scrub_date=$(printf '%s' "$scan_line" | sed -n 's/.* on //p')
		if [ -n "$scrub_date" ]; then
			last_scrub=$(date -d "$scrub_date" +%s 2>/dev/null || printf '0')
		fi
		state_tag=$(escape_tag "$state")
		append_line "zfs_scrub,host=$HOST_TAG,pool=$pool_tag,state=$state_tag errors=$(field_i v "$scrub_errors" | sed 's/^v=//'),last_scrub_timestamp=$(field_i v "$last_scrub" | sed 's/^v=//'),state_code=$(field_i v "$state_code" | sed 's/^v=//') $TS"

		printf '%s\n' "$status" | awk '
			$1 == "config:" { in_config=1; next }
			in_config && $1 == "errors:" { exit }
			in_config && $1 == "NAME" { in_table=1; next }
			in_table && NF >= 5 {
				read_err=$(NF-2)
				write_err=$(NF-1)
				cksum_err=$NF
				if (read_err ~ /^[0-9]+$/ && write_err ~ /^[0-9]+$/ && cksum_err ~ /^[0-9]+$/) {
					print $1 "\t" read_err "\t" write_err "\t" cksum_err
				}
			}
		' |
		while IFS='	' read -r vdev read_err write_err cksum_err; do
			[ -n "$vdev" ] || continue
			vdev_tag=$(escape_tag "$vdev")
			append_line "zfs_vdev_errors,host=$HOST_TAG,pool=$pool_tag,vdev=$vdev_tag read_errors=$(field_i v "$read_err" | sed 's/^v=//'),write_errors=$(field_i v "$write_err" | sed 's/^v=//'),checksum_errors=$(field_i v "$cksum_err" | sed 's/^v=//') $TS"
		done
	done
}


collect_io() {
	if ! have_cmd zpool; then
		return 0
	fi

	zpool list -H -o name 2>/dev/null |
	while IFS= read -r pool; do
		[ -n "$pool" ] || continue
		pool_tag=$(escape_tag "$pool")

		zpool iostat -Hp -v "$pool" 1 2 2>/dev/null | awk -v pool="$pool" '
			NF >= 7 {
				rows[++n] = $0
			}
			END {
				start = 0
				seen_pool = 0
				for (i = 1; i <= n; i++) {
					split(rows[i], f)
					if (f[1] == pool) {
						seen_pool++
						if (seen_pool == 2) {
							start = i
							break
						}
					}
				}
				if (start == 0) {
					for (i = 1; i <= n; i++) {
						split(rows[i], f)
						if (f[1] == pool) {
							start = i
							break
						}
					}
				}
				for (i = start; i <= n && start > 0; i++) {
					split(rows[i], f)
					if (i > start && f[1] == pool) {
						break
					}
					if (f[4] ~ /^[0-9]+$/ && f[5] ~ /^[0-9]+$/ && f[6] ~ /^[0-9]+$/ && f[7] ~ /^[0-9]+$/) {
						print f[1] "\t" f[4] "\t" f[5] "\t" f[6] "\t" f[7]
					}
				}
			}
		' |
		while IFS='	' read -r name read_ops write_ops read_bytes write_bytes; do
			[ -n "$name" ] || continue
			if [ "$name" = "$pool" ]; then
				append_line "zfs_io,host=$HOST_TAG,pool=$pool_tag,target=pool read_ops=$(field_i v "$read_ops" | sed 's/^v=//'),write_ops=$(field_i v "$write_ops" | sed 's/^v=//'),read_bytes_per_sec=$(field_i v "$read_bytes" | sed 's/^v=//'),write_bytes_per_sec=$(field_i v "$write_bytes" | sed 's/^v=//') $TS"
			else
				vdev_tag=$(escape_tag "$name")
				append_line "zfs_io,host=$HOST_TAG,pool=$pool_tag,target=vdev,vdev=$vdev_tag read_ops=$(field_i v "$read_ops" | sed 's/^v=//'),write_ops=$(field_i v "$write_ops" | sed 's/^v=//'),read_bytes_per_sec=$(field_i v "$read_bytes" | sed 's/^v=//'),write_bytes_per_sec=$(field_i v "$write_bytes" | sed 's/^v=//') $TS"
			fi
		done
	done
}

collect_arc() {
	arcstats=/proc/spl/kstat/zfs/arcstats
	[ -r "$arcstats" ] || return 0

	size=$(awk '$1 == "size" { print $3; exit }' "$arcstats")
	c=$(awk '$1 == "c" { print $3; exit }' "$arcstats")
	c_max=$(awk '$1 == "c_max" { print $3; exit }' "$arcstats")
	hits=$(awk '$1 == "hits" { print $3; exit }' "$arcstats")
	misses=$(awk '$1 == "misses" { print $3; exit }' "$arcstats")

	size=${size:-0}
	c=${c:-0}
	c_max=${c_max:-0}
	hits=${hits:-0}
	misses=${misses:-0}
	hit_ratio=$(awk -v h="$hits" -v m="$misses" 'BEGIN { t=h+m; if (t > 0) printf "%.4f", (h * 100) / t; else printf "0" }')

	append_line "zfs_arc,host=$HOST_TAG size_bytes=$(field_i v "$size" | sed 's/^v=//'),c_bytes=$(field_i v "$c" | sed 's/^v=//'),c_max_bytes=$(field_i v "$c_max" | sed 's/^v=//'),hits_total=$(field_i v "$hits" | sed 's/^v=//'),misses_total=$(field_i v "$misses" | sed 's/^v=//'),hit_ratio_percent=$hit_ratio $TS"
}

collect_datasets() {
	if ! have_cmd zfs; then
		log "zfs command not found, skipping dataset metrics"
		return 0
	fi

	zfs list -Hp -t filesystem,volume -o name,used,available,referenced,compressratio 2>/dev/null |
	while IFS='	' read -r dataset used available referenced compressratio; do
		[ -n "$dataset" ] || continue
		dataset_tag=$(escape_tag "$dataset")
		append_line "zfs_dataset,host=$HOST_TAG,dataset=$dataset_tag used_bytes=$(field_i v "$used" | sed 's/^v=//'),available_bytes=$(field_i v "$available" | sed 's/^v=//'),referenced_bytes=$(field_i v "$referenced" | sed 's/^v=//'),compressratio=$(ratio_or_zero "$compressratio") $TS"
	done
}

collect_pools
collect_io
collect_arc
collect_datasets

if [ ! -s "$TMP_FILE" ]; then
	log "no metrics collected"
	exit 0
fi

WRITE_URL="${INFLUX_URL%/}/api/v2/write?org=${INFLUX_ORG}&bucket=${INFLUX_BUCKET}&precision=s"

curl -fsS \
	--connect-timeout "$CURL_TIMEOUT" \
	--max-time "$CURL_TIMEOUT" \
	-X POST \
	-H "Authorization: Token ${INFLUX_TOKEN}" \
	--data-binary "@$TMP_FILE" \
	"$WRITE_URL" >/dev/null
